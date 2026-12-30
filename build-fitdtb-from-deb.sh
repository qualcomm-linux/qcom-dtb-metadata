#!/usr/bin/env bash
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
#
# SPDX-License-Identifier: BSD-3-Clause-Clear
#
# build-fitdtb-from-deb.sh
#
# Build the FIT DTB image (dtb.bin) from a linux-modules (or linux-image) .deb
# the same way the qcom-distro-images "Build FIT DTB image" stage does: a plain
# build first, then a retry with pruning if some ITS entries have no DTB in the
# .deb.
#
# The log explains, for every configuration in the ITS, which SoC it belongs
# to, whether the --soc/--board filter kept it, which of its DTB/DTBO files
# are present in the .deb, and whether it ended up in dtb.bin. A pruned
# dtb.bin silently lacks those boards, which is otherwise only found at boot.
#
# Usage:
#   ./build-fitdtb-from-deb.sh <linux-modules.deb> [options]
#   ./build-fitdtb-from-deb.sh --kernel-deb <linux-modules.deb> [options]
#
# Options:
#   --out <file>          Output image (default: dtb.bin)
#   --prune <mode>        Fallback when the plain build fails:
#                           configs  (default) drop confs with a missing DTB/DTBO
#                           overlays drop only the missing DTBOs from confs
#                           none     fail instead of pruning
#   --soc <soc>...        Only build configurations for these SoCs
#                         (default: the FIT SoCs below; 'all' = every SoC)
#   --board <board>...    Further filter the --soc selection
#   --size <MB>           FAT image size (default: 4)
#   --compress <none|lzma>
#   --build-log <file>    Keep the full build-dtb-image.sh output in <file>
#   -h, --help            Show this help

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BUILD_DTB="${SCRIPT_DIR}/build-dtb-image.sh"
ITS_FILE="${SCRIPT_DIR}/qcom-next-fitimage.its"
METADATA_DTS="${SCRIPT_DIR}/qcom-metadata.dts"

KERNEL_DEB=""
DTB_BIN="dtb.bin"
PRUNE="configs"
BUILD_LOG=""
COMPRESS="none"
# SoCs whose boards boot from the FIT DTB image; used when --soc is not given.
DEFAULT_FIT_SOCS=(hamoa purwa qcs6490 qcs5430 qcs8275 qcs9075 shikracqm shikracqs shikraiqs)
SOC_FILTER=()
BOARD_FILTER=()
EXTRA_ARGS=()

usage() {
    sed -n '/^# Usage:/,/^#   -h, --help/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2
    exit "${1:-1}"
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --kernel-deb) KERNEL_DEB="$2"; shift 2 ;;
        --out)        DTB_BIN="$2";    shift 2 ;;
        --prune)      PRUNE="$2";      shift 2 ;;
        --build-log)  BUILD_LOG="$2";  shift 2 ;;
        --size)       EXTRA_ARGS+=("$1" "$2"); shift 2 ;;
        --compress)   COMPRESS="$2"; EXTRA_ARGS+=("$1" "$2"); shift 2 ;;
        --soc|--board)
            opt="$1"; shift
            [[ $# -gt 0 && "$1" != -* ]] || { echo "[ERROR] ${opt} needs at least one value." >&2; usage; }
            while [[ $# -gt 0 && "$1" != -* ]]; do
                if [[ "${opt}" == --soc ]]; then SOC_FILTER+=("$1"); else BOARD_FILTER+=("$1"); fi
                shift
            done
            ;;
        -h|--help) usage 0 ;;
        -*) echo "[ERROR] Unknown option: $1" >&2; usage ;;
        *)
            [[ -z "${KERNEL_DEB}" ]] || { echo "[ERROR] Only one .deb can be given." >&2; usage; }
            KERNEL_DEB="$1"; shift
            ;;
    esac
done

[[ -n "${KERNEL_DEB}" ]] || { echo "[ERROR] A linux-modules .deb is required." >&2; usage; }
[[ -f "${KERNEL_DEB}" ]] || { echo "[ERROR] Kernel .deb '${KERNEL_DEB}' not found." >&2; exit 1; }
[[ -x "${BUILD_DTB}" ]] || { echo "[ERROR] ${BUILD_DTB} not found or not executable." >&2; exit 1; }
case "${PRUNE}" in
    configs|overlays|none) ;;
    *) echo "[ERROR] --prune must be one of: configs, overlays, none." >&2; exit 1 ;;
esac

soc_source="--soc"
if (( ${#SOC_FILTER[@]} == 0 )); then
    SOC_FILTER=("${DEFAULT_FIT_SOCS[@]}")
    soc_source="default FIT SoCs"
elif [[ " ${SOC_FILTER[*]} " == *" all "* ]]; then
    (( ${#SOC_FILTER[@]} == 1 )) || { echo "[ERROR] --soc all cannot be combined with other SoCs." >&2; exit 1; }
    SOC_FILTER=()
    soc_source="--soc all"
fi
(( ${#SOC_FILTER[@]} ))   && EXTRA_ARGS+=(--soc "${SOC_FILTER[@]}")
(( ${#BOARD_FILTER[@]} )) && EXTRA_ARGS+=(--board "${BOARD_FILTER[@]}")

WORK_DIR="$(mktemp -d -t fitdtb-deb-XXXXXX)"
trap 'rm -rf "${WORK_DIR}"' EXIT
plain_log="${WORK_DIR}/plain.log"
prune_log="${WORK_DIR}/prune.log"

# DTB/DTBO basenames shipped in the .deb, as build-dtb-image.sh stages them.
dpkg-deb -c "${KERNEL_DEB}" | awk '{print $NF}' | grep -E '\.dtbo?$' \
    | sed 's|.*/||' | sort -u > "${WORK_DIR}/deb-dtbs.txt"
dtb_count="$(wc -l < "${WORK_DIR}/deb-dtbs.txt")"
if (( dtb_count == 0 )); then
    echo "[ERROR] No .dtb/.dtbo files found in $(basename "${KERNEL_DEB}")." >&2
    exit 1
fi

# SoC names from /soc in qcom-metadata.dts (same source as build-dtb-image.sh).
awk '/^\tsoc[[:space:]]*\{/ {in_node=1; next}
     in_node && /^\t\t[a-z]/ {match($0, /[a-z][a-z0-9-]*/); print substr($0, RSTART, RLENGTH)}
     in_node && /^\t\};/ {exit}' "${METADATA_DTS}" > "${WORK_DIR}/socs.txt"

pkg_ver="$(dpkg-deb -f "${KERNEL_DEB}" Package Version 2>/dev/null | awk -F': ' '{printf "%s ", $2}')"

echo "================================================================"
echo " FIT DTB build from kernel .deb"
echo "================================================================"
echo "[INFO] Kernel deb   : ${KERNEL_DEB}"
echo "[INFO] Package      : ${pkg_ver:-unknown}"
echo "[INFO] DTB/DTBO     : ${dtb_count} file(s) in the .deb"
echo "[INFO] ITS          : ${ITS_FILE} ($(grep -cP '^\t\tconf-[0-9]+ \{' "${ITS_FILE}") configurations)"
echo "[INFO] SoC filter   : ${SOC_FILTER[*]:-<none, all SoCs>} (${soc_source})"
echo "[INFO] Board filter : ${BOARD_FILTER[*]:-<none>}"
echo "[INFO] Prune mode   : ${PRUNE}"
echo "[INFO] Output       : ${DTB_BIN}"

# ---------------------------------------------------------------------------
# 1. Plain build. When it passes, every selected ITS entry has its DTB.
# ---------------------------------------------------------------------------
build_args=(--kernel-deb "${KERNEL_DEB}" --out "${DTB_BIN}" "${EXTRA_ARGS[@]+"${EXTRA_ARGS[@]}"}")
mode="plain"

echo
echo "[INFO] Plain build: build-dtb-image.sh ${build_args[*]}"
rm -f "${DTB_BIN}"
if "${BUILD_DTB}" "${build_args[@]}" >"${plain_log}" 2>&1; then
    echo "[INFO] Plain build succeeded."
else
    grep -E '^\[(ERROR|WARN)\]' "${plain_log}" | tail -n 5 | sed 's/^/        /' || true
    if [[ "${PRUNE}" == "none" ]]; then
        [[ -z "${BUILD_LOG}" ]] || cp "${plain_log}" "${BUILD_LOG}"
        cat "${plain_log}" >&2
        echo "[ERROR] Plain build failed and --prune none was given." >&2
        exit 1
    fi

    # -----------------------------------------------------------------------
    # 2. Retry with pruning, as the distro stage does.
    # -----------------------------------------------------------------------
    echo "[WARN] Plain build failed. Retrying with --prune-${PRUNE}."
    rm -f "${DTB_BIN}"
    prune_rc=0
    "${BUILD_DTB}" "${build_args[@]}" "--prune-${PRUNE}" >"${prune_log}" 2>&1 || prune_rc=$?
    if (( prune_rc != 0 )); then
        [[ -z "${BUILD_LOG}" ]] || cat "${plain_log}" "${prune_log}" > "${BUILD_LOG}"
        cat "${prune_log}" >&2
        echo "[ERROR] Build failed even with --prune-${PRUNE} (exit ${prune_rc})." >&2
        exit "${prune_rc}"
    fi
    echo "[INFO] Pruned build succeeded."
    mode="${PRUNE}"
fi
if [[ -n "${BUILD_LOG}" ]]; then
    if [[ "${mode}" == plain ]]; then cp "${plain_log}" "${BUILD_LOG}"
    else cat "${plain_log}" "${prune_log}" > "${BUILD_LOG}"; fi
    echo "[INFO] Full build log: ${BUILD_LOG}"
fi

# ---------------------------------------------------------------------------
# 3. Configurations actually present in dtb.bin.
# ---------------------------------------------------------------------------
: > "${WORK_DIR}/fit-compats.txt"
fit_checked=0
if [[ "${COMPRESS}" == "none" ]] && command -v fdtget >/dev/null \
   && mcopy -o -i "${DTB_BIN}" ::/qclinux_fit.img "${WORK_DIR}/fit.img" 2>/dev/null; then
    for c in $(fdtget -l "${WORK_DIR}/fit.img" /configurations); do
        fdtget "${WORK_DIR}/fit.img" "/configurations/${c}" compatible
    done | sort -u > "${WORK_DIR}/fit-compats.txt"
    fit_checked=1
fi

# ---------------------------------------------------------------------------
# 4. Per-configuration report.
#
# Selection mirrors filter_its in build-dtb-image.sh: a conf is kept when its
# compatible contains any --soc value, and (if given) any --board value, as a
# case-insensitive substring. Its SoC is the longest metadata SoC name found
# in the compatible.
# ---------------------------------------------------------------------------
echo
awk -v socf="${SOC_FILTER[*]:-}" -v boardf="${BOARD_FILTER[*]:-}" \
    -v mode="${mode}" -v fit_checked="${fit_checked}" '
FILENAME == ARGV[1] { file = 1 }
FILENAME == ARGV[2] { file = 2 }
FILENAME == ARGV[3] { file = 3 }
FILENAME == ARGV[4] { file = 4 }
file == 1 { have[$0] = 1; next }
file == 2 { socs[++nsoc] = $0; next }
file == 3 { infit[$0] = 1; nfit++; next }
file == 4 && /^\t\tfdt-[^ ]+ \{/ { match($0, /fdt-[^ ]+/); label = substr($0, RSTART, RLENGTH); next }
file == 4 && /incbin/ && label != "" {
    path = $0; sub(/.*incbin\/\("/, "", path); sub(/".*/, "", path); sub(/.*\//, "", path)
    img[label] = path; label = ""; next
}
file == 4 && /^\t\tconf-[0-9]+ \{/ { match($0, /conf-[0-9]+/); cur = substr($0, RSTART, RLENGTH); order[++nconf] = cur; next }
file == 4 && cur != "" && /compatible[[:space:]]*=/ { match($0, /"[^"]+"/); compat[cur] = substr($0, RSTART+1, RLENGTH-2); next }
file == 4 && cur != "" && /^[[:space:]]*fdt[[:space:]]*=/ {
    s = $0; fdts[cur] = ""
    while (match(s, /"[^"]+"/)) { fdts[cur] = fdts[cur] " " substr(s, RSTART+1, RLENGTH-2); s = substr(s, RSTART+RLENGTH) }
    next
}
file == 4 && /^\t\t\};/ { cur = ""; next }

END {
    ns = split(tolower(socf), sl, " "); nb = split(tolower(boardf), bl, " ")
    for (i = 1; i <= nconf; i++) {
        c = order[i]; lc = tolower(compat[c])

        best = ""
        for (k = 1; k <= nsoc; k++)
            if (index(lc, socs[k]) && length(socs[k]) > length(best)) best = socs[k]
        if (best == "") best = "(unmapped)"
        soc_of[c] = best
        if (!(best in seen)) { seen[best] = 1; soc_order[++nsoc_seen] = best }

        sel = 1
        if (ns) { sel = 0; for (k = 1; k <= ns; k++) if (index(lc, sl[k])) sel = 1; }
        if (sel && nb) { sel = 0; for (k = 1; k <= nb; k++) if (index(lc, bl[k])) sel = 1; }

        n = split(fdts[c], f, " "); detail = ""; miss_dtb = 0; miss_dtbo = 0; missing[c] = ""
        for (k = 1; k <= n; k++) {
            file_name = (f[k] in img) ? img[f[k]] : substr(f[k], 5)
            ok = (file_name in have)
            if (!ok) { if (file_name ~ /\.dtbo$/) miss_dtbo++; else miss_dtb++; missing[c] = missing[c] " " file_name }
            detail = detail sprintf("\n             %s %s", ok ? "[ok]     " : "[MISSING]", file_name)
        }

        if (!sel)                                   st = "FILTERED"
        else if (miss_dtb || (miss_dtbo && mode != "overlays")) st = "PRUNED"
        else if (miss_dtbo)                         st = "PARTIAL"
        else                                        st = "INCLUDED"

        if (fit_checked && sel) {
            present = (compat[c] in infit)
            if (present && st == "PRUNED")   st = st "?"
            if (!present && st != "PRUNED")  st = st "?"
        }

        status[c] = st; det[c] = detail
        cnt[best, st]++; tot[best]++; all[st]++
    }

    for (k = 1; k <= nsoc_seen; k++) {
        s = soc_order[k]
        if (tot[s] == cnt[s, "FILTERED"]) continue
        printf "---- SoC %s ----\n", s
        for (i = 1; i <= nconf; i++) {
            c = order[i]
            if (soc_of[c] != s || status[c] == "FILTERED") continue
            printf "  %-9s %-8s %s%s\n", status[c], c, compat[c], det[c]
        }
    }

    printf "\n[INFO] Selected %d configuration(s): %d included, %d partial, %d pruned.\n", nconf - all["FILTERED"], all["INCLUDED"], all["PARTIAL"], all["PRUNED"]
    printf "Legend: INCLUDED all DTB/DTBO present | PARTIAL kept without missing DTBO(s) (--prune overlays)\n"
    printf "        PRUNED dropped, DTB/DTBO missing from the .deb\n"
    if (fit_checked) {
        mism = 0
        for (i = 1; i <= nconf; i++) if (status[order[i]] ~ /\?$/) mism++
        if (mism) printf "        ? = expected status disagrees with dtb.bin (please report)\n"
        printf "[INFO] dtb.bin contains %d configuration(s)%s.\n", nfit, mism ? sprintf(", %d mismatch(es) with the analysis", mism) : ", matching the analysis"
    } else {
        printf "[INFO] dtb.bin contents not cross-checked (compressed image or fdtget missing).\n"
    }

    if (all["PRUNED"] || all["PARTIAL"]) {
        printf "\n================ Pruned configurations summary ================\n"
        for (pass = 1; pass <= 2; pass++) {
            want = (pass == 1) ? "PRUNED" : "PARTIAL"
            if (!all[want]) continue
            printf "%s (%d) %s:\n", want, all[want], (pass == 1) ? "- not in dtb.bin" : "- in dtb.bin without the missing overlay(s)"
            for (i = 1; i <= nconf; i++) {
                c = order[i]
                if (status[c] !~ "^" want) continue
                printf "  %-8s %-45s missing:%s\n", c, compat[c], missing[c]
            }
        }
        printf "===============================================================\n"
    }
}' "${WORK_DIR}/deb-dtbs.txt" "${WORK_DIR}/socs.txt" "${WORK_DIR}/fit-compats.txt" "${ITS_FILE}"

[[ "${mode}" == plain ]] \
    && echo "[INFO] Done: ${DTB_BIN} (plain build, nothing pruned)." \
    || echo "[WARN] Done: ${DTB_BIN} built with --prune-${mode}; PRUNED boards are not in it."
