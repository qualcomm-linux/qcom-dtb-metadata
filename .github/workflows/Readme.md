# List of workflows and actions
This folder contains workflows that are helpful for maintaining a smooth and secure development process. The workflows should be enabled for open-source projects.

Workflows:
1. `qcom-preflight-checks.yml` - This workflow runs several preflight checks, including copyight, email, repolinter, and security checks.  See [qualcomm/qcom-actions](https://github.com/qualcomm/qcom-actions)
2. `stale-issues.yaml` - This workflow will periodically run every 30 days to check for stalled issues and PRs. If the workflow detects any stalled issues and/or PRs, it will automatically leave just a comment to draw attention.
3. `fitdtb-kernel-sync.yml` - Nightly (and on demand) on the lecore self-hosted runner: downloads the latest nightly ubuntu-qcom-kernel `linux-modules` deb from S3 and stores it as a workflow artifact. Never runs PR code.
4. `fitdtb-prune-check.yml` - On every PR (GitHub-hosted, PR code only), builds `dtb.bin` against the deb from the latest kernel sync run the same way the qcom-distro-images FIT DTB stage does (plain build, `--prune` fallback), and fails if any fdt image or configuration is pruned that is not listed in `ci/fitdtb-prune-exceptions.txt`. Run locally with `ci/check-fitdtb-prune.sh --kernel-deb <linux-modules.deb> --soc <socs...>`.
