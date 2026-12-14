# gha-runner-discard-bench

Measures what the `discard` mount option on `/` costs when a job deletes many files on GitHub-hosted Ubuntu runners.

Each job runs on a fresh runner and:

1. prints the machine, the root disk and how `/` is mounted
2. deletes preinstalled directories such as `/usr/local/lib/android`, either as the image ships or after `sudo mount -o remount,nodiscard /`
3. creates and deletes a synthetic tree (100,000 files of 16 KiB and 8 files of 256 MiB) four times, switching `discard` on and off between rounds

For every delete it records the `rm -rf` time, the following `sync` time, how long discard requests keep arriving afterwards, and the discard counters from `/sys/block/<disk>/stat`.

## Run

Fork the repository, enable Actions on the fork, then:

```bash
gh workflow run discard-bench --repo <owner>/gha-runner-discard-bench
```

The default inputs start 60 benchmark jobs (6 runner labels × 2 modes × 5 repetitions). For a quick check, narrow them to 4 jobs:

```bash
gh workflow run discard-bench --repo <owner>/gha-runner-discard-bench -f runners='["ubuntu-22.04"]' -f reps='[1,2]'
```

The run summary shows the comparison table and the machines the jobs landed on. The raw rows are in the `all-results` artifact.

## Checking the image change

The `fstab-check` workflow takes the `/etc/fstab` edit from a runner-images commit and tries it on fresh runners, one job per runner label:

1. runs that commit's `Root filesystem performance options` tests on the image as shipped
2. repeats the boot-time remount (`systemd-remount-fs`) from a `nodiscard` mount, first with `/etc/fstab` as shipped and then with the edit applied
3. re-runs the cloud-init `mounts` module and checks that the root entry stays as edited
4. runs the tests again

```bash
gh workflow run fstab-check --repo <owner>/gha-runner-discard-bench -f repository=<owner>/runner-images -f ref=<commit>
```

It does not build an image or reboot the runner.

## Results

- [2026-12-12](results/2026-12-12.md)
- [2026-12-14, Azure VM check of the `/etc/fstab` change](results/2026-12-14-azure-vm.md)
