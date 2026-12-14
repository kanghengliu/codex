#!/usr/bin/env bash
# Download all P0/P1 arXiv papers from learning/papers/README.md into learning/papers/pdfs/.
# Usage: bash learning/papers/fetch_papers.sh [--p0-only]
# Re-runnable: existing non-empty PDFs are skipped. Non-arXiv items (blogs, OSDI/ICML-only
# papers such as Orca and BFCL) are not downloaded; see README.md for their links.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT_DIR="${SCRIPT_DIR}/pdfs"
mkdir -p "${OUT_DIR}"

P0_ONLY=0
if [[ "${1:-}" == "--p0-only" ]]; then P0_ONLY=1; fi

# Format: "<tier> <arxiv-id> <slug>"  (IDs verified against the arXiv API on 2026-12-14)
PAPERS=(
  "P0 2201.11903 chain-of-thought"
  "P0 2210.03629 react"
  "P0 2303.11366 reflexion"
  "P0 2310.08560 memgpt"
  "P1 2302.04761 toolformer"
  "P1 2205.00445 mrkl-systems"
  "P1 2203.11171 self-consistency-improves-cot"
  "P1 2305.10601 tree-of-thoughts"
  "P1 2303.17651 self-refine"
  "P1 2305.15334 gorilla"
  "P1 2307.16789 toolllm"
  "P0 2310.06770 swe-bench"
  "P0 2405.15793 swe-agent"
  "P0 2407.01489 agentless"
  "P0 2402.01030 codeact"
  "P0 2601.11868 terminal-bench"
  "P1 2410.03859 swe-bench-multimodal"
  "P1 2505.23419 swe-bench-goes-live"
  "P1 2509.16941 swe-bench-pro"
  "P1 2407.16741 openhands"
  "P1 2404.05427 autocoderover"
  "P1 2412.21139 swe-gym"
  "P1 2504.21798 swe-smith"
  "P1 2403.07974 livecodebench"
  "P1 2502.12115 swe-lancer"
  "P1 2307.13854 webarena"
  "P1 2404.07972 osworld"
  "P1 2306.06070 mind2web"
  "P1 2401.01614 seeact"
  "P1 2310.11441 set-of-mark-prompting"
  "P1 2501.12326 ui-tars"
  "P0 2406.12045 tau-bench"
  "P0 2503.14499 metr-time-horizons"
  "P1 2506.07982 tau2-bench"
  "P1 2311.12983 gaia"
  "P1 2308.03688 agentbench"
  "P0 2503.13657 mast-multi-agent-failures"
  "P1 2308.08155 autogen"
  "P1 2308.00352 metagpt"
  "P0 2203.02155 instructgpt"
  "P0 2501.12948 deepseek-r1"
  "P1 2305.18290 dpo"
  "P1 2402.03300 deepseekmath-grpo"
  "P1 2305.20050 lets-verify-step-by-step"
  "P1 2502.18449 swe-rl"
  "P0 2302.12173 indirect-prompt-injection"
  "P0 2503.18813 camel-prompt-injection"
  "P1 2406.13352 agentdojo"
  "P1 2403.02691 injecagent"
  "P1 2506.08837 pi-design-patterns"
  "P1 2603.02277 sandbox-escape-bench"
  "P1 2507.11473 chain-of-thought-monitorability"
  "P0 2309.06180 pagedattention-vllm"
  "P0 2307.03172 lost-in-the-middle"
  "P1 2312.07104 sglang-radixattention"
  "P1 2205.14135 flashattention"
  "P1 2211.17192 speculative-decoding"
  "P1 2512.22087 context-as-a-tool"
)

ok=0; skipped=0; failed=0
for entry in "${PAPERS[@]}"; do
  read -r tier id slug <<<"${entry}"
  if [[ ${P0_ONLY} -eq 1 && "${tier}" != "P0" ]]; then continue; fi
  dest="${OUT_DIR}/${tier}_${slug}_${id}.pdf"
  if [[ -s "${dest}" ]]; then
    skipped=$((skipped + 1)); continue
  fi
  echo "fetching ${tier} ${id} (${slug})"
  if curl -fsSL --retry 3 --retry-delay 2 -m 180 -A "paper-fetch-script/1.0" \
       -o "${dest}.part" "https://arxiv.org/pdf/${id}"; then
    # Sanity check: arXiv sometimes returns an HTML page instead of a PDF.
    if head -c 5 "${dest}.part" | grep -q '%PDF-'; then
      mv "${dest}.part" "${dest}"; ok=$((ok + 1))
    else
      echo "  warning: ${id} did not return a PDF" >&2
      rm -f "${dest}.part"; failed=$((failed + 1))
    fi
  else
    echo "  warning: download failed for ${id}" >&2
    rm -f "${dest}.part"; failed=$((failed + 1))
  fi
  sleep 1  # be polite to arxiv.org
done

echo "done: ${ok} downloaded, ${skipped} already present, ${failed} failed -> ${OUT_DIR}"
[[ ${failed} -eq 0 ]]
