# gha-runner-discard-bench

Measures what the `discard` mount option on `/` costs when a job deletes many files on GitHub-hosted Ubuntu runners.

Each job runs on a fresh runner and:

1. prints the machine, the root disk and how `/` is mounted
2. deletes preinstalled directories such as `/usr/local/lib/android`, either as the image ships or after `sudo mount -o remount,nodiscard /`
3. creates and deletes a synthetic tree (100,000 files of 16 KiB and 8 files of 256 MiB) four times, switching `discard` on and off between rounds

For every delete it records the `rm -rf` time, the following `sync` time, how long discard requests keep arriving afterwards, and the discard counters from `/sys/block/<disk>/stat`.

## Run

```bash
gh workflow run discard-bench
```

The run summary shows the comparison table and the machines the jobs landed on. The raw rows are in the `all-results` artifact.

## Results

- [2026-12-12](results/2026-12-12.md)
