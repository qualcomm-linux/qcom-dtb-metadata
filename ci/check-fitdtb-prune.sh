#!/usr/bin/env bash
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
#
# SPDX-License-Identifier: BSD-3-Clause-Clear
#
# check-fitdtb-prune.sh
#
# Build the FIT DTB image (dtb.bin) against a kernel .deb the same way the
# qcom-distro-images "Build FIT DTB image" stage does (plain build, then retry
# with --prune on failure), and fail if pruning had to drop any fdt image or
# configuration that is not listed in the exception file.
#
# A pruned entry ships a dtb.bin that silently lacks that board, which is only
# found at boot. The exception file lists the entries that are known to be
# missing from the kernel today so that they do not block unrelated PRs.
#
# Usage:
#   ci/check-fitdtb-prune.sh --kernel-deb <kernel.deb>
#                            [--soc <soc>...] [--exceptions <file>]
#                            [--out <dtb.bin>]
#
# Exception file: one entry per line, '#' starts a comment.
#   fdt:<dtb or dtbo basename>     e.g. fdt:glymur-qcb.dtb
#   conf:<configuration compatible> e.g. conf:qcom,glymur-qcb
# Shell glob patterns are accepted (e.g. conf:qcom,qcs8275-iot*).

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
METADATA_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

KERNEL_DEB=""
EXCEPTIONS="${SCRIPT_DIR}/fitdtb-prune-exceptions.txt"
DTB_BIN="dtb.bin"
SOC_FILTER=()

usage() {
    sed -n '/^# Usage:/,/^# Shell glob/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2
    exit 1
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --kernel-deb) KERNEL_DEB="$2"; shift 2 ;;
        --exceptions) EXCEPTIONS="$2"; shift 2 ;;
        --out)        DTB_BIN="$2";    shift 2 ;;
        --soc)
            shift
            while [[ $# -gt 0 && "$1" != -* ]]; do
                SOC_FILTER+=("$1"); shift
            done
            ;;
        -h|--help) usage ;;
        *) echo "[ERROR] Unknown option: $1" >&2; usage ;;
    esac
done

[[ -n "${KERNEL_DEB}" ]] || { echo "[ERROR] --kernel-deb is required." >&2; usage; }
[[ -f "${KERNEL_DEB}" ]] || { echo "[ERROR] Kernel .deb '${KERNEL_DEB}' not found." >&2; exit 1; }
[[ -f "${EXCEPTIONS}" ]] || { echo "[ERROR] Exception file '${EXCEPTIONS}' not found." >&2; exit 1; }

build_args=(--kernel-deb "${KERNEL_DEB}" --out "${DTB_BIN}")
(( ${#SOC_FILTER[@]} )) && build_args+=(--soc "${SOC_FILTER[@]}")

WORK_DIR="$(mktemp -d -t fitdtb-prune-XXXXXX)"
trap 'rm -rf "${WORK_DIR}"' EXIT
plain_log="${WORK_DIR}/plain.log"
prune_log="${WORK_DIR}/prune.log"

summary() {
    [[ -n "${GITHUB_STEP_SUMMARY:-}" ]] && printf '%s\n' "$@" >> "${GITHUB_STEP_SUMMARY}"
    return 0
}

echo "[INFO] Kernel deb: ${KERNEL_DEB}"
echo "[INFO] SoC filter: ${SOC_FILTER[*]:-<all>}"
summary "## FIT DTB prune check" "" \
        "- Kernel deb: \`$(basename "${KERNEL_DEB}")\`" \
        "- SoC filter: \`${SOC_FILTER[*]:-all}\`" ""

# ---------------------------------------------------------------------------
# 1. Plain build. When it passes, every ITS entry has its DTB: nothing to check.
# ---------------------------------------------------------------------------
rm -f "${DTB_BIN}"
echo "::group::Plain FIT build"
if "${METADATA_ROOT}/build-dtb-image.sh" "${build_args[@]}" >"${plain_log}" 2>&1; then
    cat "${plain_log}"; echo "::endgroup::"
    echo "[INFO] Plain FIT build succeeded: no fdt or configuration would be pruned."
    summary "Plain FIT build succeeded — nothing pruned. :white_check_mark:"
    exit 0
fi
cat "${plain_log}"; echo "::endgroup::"

# ---------------------------------------------------------------------------
# 2. Retry with --prune, as the distro stage does.
# ---------------------------------------------------------------------------
echo "[WARN] Plain FIT build failed. Retrying with --prune."
rm -f "${DTB_BIN}"
echo "::group::Pruned FIT build"
prune_rc=0
"${METADATA_ROOT}/build-dtb-image.sh" "${build_args[@]}" --prune >"${prune_log}" 2>&1 || prune_rc=$?
cat "${prune_log}"; echo "::endgroup::"

if (( prune_rc != 0 )); then
    echo "::error::FIT DTB build failed even with --prune (exit ${prune_rc}). See the log above."
    summary "FIT DTB build failed even with \`--prune\` (exit ${prune_rc}). :x:"
    exit "${prune_rc}"
fi

# ---------------------------------------------------------------------------
# 3. Collect dropped entries and compare against the exception list.
# ---------------------------------------------------------------------------
mapfile -t dropped < <(
    {
        sed -n 's/^.*--prune: dropped fdt: \(.*\)$/fdt:\1/p' "${prune_log}"
        sed -n 's/^.*--prune: dropped conf (compatible="\([^"]*\)").*$/conf:\1/p' "${prune_log}"
    } | sort -u
)

if (( ${#dropped[@]} == 0 )); then
    echo "::error::Plain FIT build failed but --prune dropped nothing; the failure is not a missing DTB. See the plain build log above."
    summary "Plain FIT build failed but \`--prune\` dropped nothing. :x:"
    exit 1
fi

mapfile -t patterns < <(sed -e 's/#.*//' -e 's/[[:space:]]//g' -e '/^$/d' "${EXCEPTIONS}")

declare -A pattern_used=()
unexpected=()
excepted=()
for entry in "${dropped[@]}"; do
    hit=""
    for pat in "${patterns[@]}"; do
        # shellcheck disable=SC2053  # unquoted on purpose: glob match
        if [[ "${entry}" == ${pat} ]]; then
            hit="${pat}"
            pattern_used["${pat}"]=1
            break
        fi
    done
    if [[ -n "${hit}" ]]; then
        excepted+=("${entry}")
    else
        unexpected+=("${entry}")
    fi
done

stale=()
for pat in "${patterns[@]}"; do
    [[ -n "${pattern_used[${pat}]:-}" ]] || stale+=("${pat}")
done

echo "[INFO] Pruned entries covered by $(basename "${EXCEPTIONS}") (${#excepted[@]}):"
printf '        %s\n' "${excepted[@]+"${excepted[@]}"}"

summary "| Pruned entry | Status |" "|---|---|"
for e in "${unexpected[@]+"${unexpected[@]}"}"; do summary "| \`${e}\` | :x: not in exception list |"; done
for e in "${excepted[@]+"${excepted[@]}"}";     do summary "| \`${e}\` | excepted |"; done
summary ""

if (( ${#stale[@]} )); then
    echo "[WARN] Exception entries no longer pruned; remove them from $(basename "${EXCEPTIONS}"):"
    for s in "${stale[@]}"; do
        echo "::warning file=ci/$(basename "${EXCEPTIONS}")::Stale FIT prune exception '${s}': no longer pruned against this kernel."
    done
    summary "Stale exceptions (no longer pruned, please remove):" ""
    for s in "${stale[@]}"; do summary "- \`${s}\`"; done
    summary ""
fi

if (( ${#unexpected[@]} )); then
    echo "[ERROR] --prune dropped ${#unexpected[@]} entr(y/ies) not in $(basename "${EXCEPTIONS}"):" >&2
    for u in "${unexpected[@]}"; do
        echo "::error::FIT DTB would be pruned: ${u} (DTB(s) missing from $(basename "${KERNEL_DEB}"))"
    done
    echo "        Either the DTB is not in the kernel yet (land it there first), the" >&2
    echo "        ITS references a wrong DTB name, or add a justified entry to" >&2
    echo "        ci/$(basename "${EXCEPTIONS}")." >&2
    summary "**${#unexpected[@]} pruned entr(y/ies) not in the exception list.** :x:"
    exit 1
fi

echo "[INFO] All pruned entries are covered by the exception list."
summary "All pruned entries are covered by the exception list. :white_check_mark:"
