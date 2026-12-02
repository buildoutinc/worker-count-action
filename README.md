# worker-count-action

A GitHub Action that picks how many parallel test workers a job should run from
**both** the runner's CPU cores **and** its memory.

```text
workers = floor(min((cores  - reserved-cpu)    / cpu-per-worker,
                    (memory - reserved-memory) / memory-per-worker))
          clamped to [min-workers, max-workers]
```

## Why

[`SimenB/github-actions-cpu-cores`](https://github.com/SimenB/github-actions-cpu-cores)
only counts cores. That is fine on GitHub-hosted runners, where the core-to-memory
ratio is fixed. It breaks down on self-hosted and spot runners: an "8-core" lane
can hand you a 16 vCPU / 32 GiB box, and a core-based count (`jest -w`,
`flatware -w`, Playwright workers that each boot a Rails server plus a browser)
oversubscribes memory. The job swaps, thrashes, or gets OOM-killed.

Setups that keep MySQL or Elasticsearch data on tmpfs make it worse, because the
databases are using the same RAM the workers need. This action takes the smaller
of the CPU bound and the memory bound, after reserving room for those services.

## Usage

Pin the action to a full commit SHA (see [Pinning](#pinning)). In the examples,
`<sha>` is the commit for the release you choose.

### Jest

```yaml
- id: workers
  uses: buildoutinc/worker-count-action@<sha> # v1.0.0
  with:
    memory-per-worker: 1Gi
    reserved-memory: 2Gi

- run: yarn jest -w "$JEST_WORKERS"
  env:
    JEST_WORKERS: ${{ steps.workers.outputs.count }}
```

### RSpec with Flatware and MySQL + Elasticsearch service containers

The service containers share the runner's CPU and memory, so reserve them.

```yaml
jobs:
  rspec:
    runs-on: [self-hosted, linux, x64, lane-8-core]
    services:
      mysql:
        image: mysql:8.4
        # ...
      elasticsearch:
        image: docker.elastic.co/elasticsearch/elasticsearch:8.15.0
        env:
          ES_JAVA_OPTS: -Xms2g -Xmx2g
        # ...
    steps:
      - uses: actions/checkout@<sha> # vX.Y.Z

      - id: workers
        uses: buildoutinc/worker-count-action@<sha> # v1.0.0
        with:
          cpu-per-worker: "1"
          memory-per-worker: 3Gi
          reserved-cpu: "2"        # MySQL + Elasticsearch
          reserved-memory: 8Gi     # 2 GiB ES heap + ES overhead + MySQL buffer pool + tmpfs data
          max-workers: "16"

      - run: bundle exec flatware rspec -w "$WORKERS"
        env:
          WORKERS: ${{ steps.workers.outputs.count }}
```

### Playwright, where each worker is a Rails server plus a browser

```yaml
- id: workers
  uses: buildoutinc/worker-count-action@<sha> # v1.0.0
  with:
    cpu-per-worker: "2"
    memory-per-worker: 8Gi
    reserved-memory: 4Gi

- run: yarn playwright test --workers "$WORKERS"
  env:
    WORKERS: ${{ steps.workers.outputs.count }}
```

Each run writes a notice like this to the log and a small table to the job summary:

```text
16 cores, 2 reserved, 2 per worker: 7; 31,900 MiB, 6,144 reserved, 8,192 per worker: 3; count 3 (limited by memory)
```

## Inputs

All inputs are optional strings.

| Input | Default | Description |
|---|---|---|
| `cpu-per-worker` | `1` | Cores each worker needs. Decimals allowed: `0.5` = 2 workers per core, `2` = one worker per 2 cores. Must be > 0. |
| `memory-per-worker` | `0` | Memory each worker needs, e.g. `512Mi`, `8Gi`, `2048`. `0` disables the memory bound. |
| `reserved-cpu` | `0` | Cores kept free for services (MySQL, Elasticsearch, Redis, the runner). Decimals allowed. |
| `reserved-memory` | `0` | Memory kept free for services. Same units as `memory-per-worker`. |
| `min-workers` | `1` | Lower bound. Must be at least 1. |
| `max-workers` | `0` | Upper bound. `0` means no cap. Must be `0` or >= `min-workers`. |

**Memory units are binary.** `Mi`, `MiB`, `M`, `MB` all mean MiB (1,048,576 bytes);
`Gi`, `GiB`, `G`, `GB` all mean GiB. A bare number is MiB. Units are
case-insensitive. Anything else (`K`, `Ti`, ...) is rejected.

Invalid input (negative or non-numeric values, unknown units, `max-workers` below
`min-workers`) fails the step with an `::error::` annotation.

## Outputs

| Output | Example | Description |
|---|---|---|
| `count` | `3` | Number of workers to run. |
| `cores` | `16` | Detected cores, after the cgroup CPU quota on Linux. |
| `memory-mib` | `31900` | Detected memory in MiB, after the cgroup memory limit on Linux. |
| `limited-by` | `memory` | What decided the count: `cpu`, `memory`, `max-workers` or `min-workers`. |
| `reason` | see above | One human-readable line explaining the calculation. |

## How detection works

| OS | Cores | Memory |
|---|---|---|
| Linux | `nproc` (respects CPU affinity and cpusets), lowered to `ceil(quota / period)` from cgroup v2 `/sys/fs/cgroup/cpu.max` when it has a quota | `MemTotal` from `/proc/meminfo`, lowered to the cgroup limit: v2 `/sys/fs/cgroup/memory.max` (unless `max`) or v1 `/sys/fs/cgroup/memory/memory.limit_in_bytes` (when below host memory) |
| macOS | `sysctl -n hw.logicalcpu` | `sysctl -n hw.memsize` |
| Windows (Git Bash) | `$NUMBER_OF_PROCESSORS` | `(Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory` via PowerShell |

Things to know:

- **`MemTotal` is below the instance's nominal RAM.** The kernel keeps memory for
  itself before reporting `MemTotal`, so a "32 GiB" instance typically reports
  around 31-31.5 GiB, and the larger the box, the larger the gap. The tool counts
  what the OS reports, not the instance type's marketing number. If your
  `memory-per-worker` divides the nominal size exactly, raise `reserved-memory` a
  little or drop `memory-per-worker` a little, or you will lose a worker.
- **Total, not available, memory.** The calculation uses total memory, not what is
  free at that moment, so the count is stable across runs. Anything else on the
  box (service containers, tmpfs data, the runner agent, a Docker daemon) belongs
  in `reserved-memory`. tmpfs pages count against RAM as they fill.
- **cgroups.** The cgroup files are read at `/sys/fs/cgroup`, which is the job's
  own cgroup when the job runs in a container with a cgroup namespace (the default
  for Docker and Podman on cgroup v2). The action does not walk `/proc/self/cgroup`
  to find systemd slice limits on the host, and it does not read cgroup v1 CPU
  quotas (cpusets are still respected through `nproc`).
- **Local runs.** The script works outside Actions. Inputs are environment
  variables, and output is `key=value` lines on stdout:

  ```sh
  INPUT_CPU_PER_WORKER=2 INPUT_MEMORY_PER_WORKER=8Gi ./size-workers.sh
  ```

- **Overrides.** `SIZE_WORKERS_CORES` and `SIZE_WORKERS_MEMORY_MIB` replace
  detection entirely, which is handy for testing and for platforms the script
  does not know.

## Compared to SimenB/github-actions-cpu-cores

| | `SimenB/github-actions-cpu-cores` | this action |
|---|---|---|
| Counts cores | yes | yes, cgroup v2 CPU quota aware on Linux |
| Memory bound | no | yes, cgroup v1/v2 memory limit aware |
| Reserve capacity for services | no | `reserved-cpu`, `reserved-memory` |
| Fractional cores per worker | no | `cpu-per-worker: "0.5"` or `"2"` |
| Min/max clamps | no | `min-workers`, `max-workers` |
| Explains the result | no | `limited-by`, `reason`, notice, job summary |
| Runtime | Node | Composite action, bash only |

If your runners always have the same core-to-memory ratio and your workers are
light, `SimenB/github-actions-cpu-cores` is enough. Use this one when runner
shapes vary or workers are memory-heavy.

## Pinning

Pin this action, like any third-party action, to a full 40-character commit SHA
with the version in a comment:

```yaml
uses: buildoutinc/worker-count-action@<40-char-sha> # v1.0.0
```

Tags can be moved; a SHA cannot. Dependabot and Renovate both update SHA pins and
keep the version comment in sync. The action has no dependencies of its own at
run time, only bash, awk and the OS tools listed above.

## Development

```sh
shellcheck size-workers.sh test/size-workers.test.sh
bash test/size-workers.test.sh
/bin/bash test/size-workers.test.sh   # macOS: check bash 3.2 compatibility
```

The tests need no dependencies. Linux detection is tested on any OS through
fixture files: `SIZE_WORKERS_PLATFORM`, `SIZE_WORKERS_NPROC`,
`SIZE_WORKERS_PROC_MEMINFO` and `SIZE_WORKERS_CGROUP_ROOT` point the script at
them.

## License

[MIT](LICENSE)
