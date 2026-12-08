#!/usr/bin/env bash
#
# Prints Trivy or Grype findings in full and fails on CRITICAL/HIGH.
# Used by the PR gate, the release gate and the scheduled rescan, so all
# three apply exactly the same rule.
#

set -euo pipefail

die() { echo "scan-report: $*" >&2; exit 2; }

JQ_PAD='
  def pad($s; $n): ($s | tostring)[0:$n] as $t
    | $t + ((" " * ($n - ($t | length))) // "");
  def line($sev; $id; $type; $pkg; $cur; $fix):
    pad($sev;9) + pad($id;20) + pad($type;11) + pad($pkg;40) + pad($cur;22) + $fix;
  def header:
    [ line("SEVERITY";"CVE";"TYPE";"PACKAGE";"INSTALLED";"FIXED IN"),
      line("--------";"---";"----";"-------";"---------";"--------") ];
'

go_directive() {
  local gomod="${1:-go.mod}"
  [ -f "${gomod}" ] && awk '/^go /{print $2; exit}' "${gomod}" || echo "unknown"
}

step_summary() {
  local scanner="$1" file="$2" image="$3"

  [ -n "${GITHUB_STEP_SUMMARY:-}" ] || return 0
  [ -f "${file}" ] || return 0

  local label jq_counts jq_rows
  case "${scanner}" in
    trivy)
      label="Trivy"
      jq_counts='[.Results[]?.Vulnerabilities[]?] as $v
        | ["CRITICAL","HIGH","MEDIUM","LOW","UNKNOWN"]
        | map(. as $s | "| \($s) | \($v | map(select((.Severity // "UNKNOWN") == $s)) | length) |")
        | join("\n")'
      jq_rows='[ .Results[]? as $r | ($r.Vulnerabilities // [])[]
                 | select(.Severity == "CRITICAL" or .Severity == "HIGH")
                 | "| \(.Severity) | \(.VulnerabilityID) | \(.PkgName) | \(.InstalledVersion // "-") | \(if (.FixedVersion // "") == "" then "_no fix_" else .FixedVersion end) |" ]
               | sort | join("\n")'
      ;;
    grype)
      label="Grype"
      jq_counts='[.matches[]?] as $v
        | ["Critical","High","Medium","Low","Negligible","Unknown"]
        | map(. as $s | "| \($s | ascii_upcase) | \($v | map(select((.vulnerability.severity // "Unknown") == $s)) | length) |")
        | join("\n")'
      jq_rows='[ .matches[]?
                 | select(.vulnerability.severity == "Critical" or .vulnerability.severity == "High")
                 | "| \(.vulnerability.severity | ascii_upcase) | \(.vulnerability.id) | \(.artifact.name) | \(.artifact.version // "-") | \(if ((.vulnerability.fix.versions // []) | length) > 0 then (.vulnerability.fix.versions | join(", ")) else "_no fix_" end) |" ]
               | sort | join("\n")'
      ;;
    *) return 0 ;;
  esac

  local rows
  rows=$(jq -r "${jq_rows}" "${file}" 2>/dev/null || echo "")

  {
    if [ -n "${rows}" ]; then
      echo "### ❌ ${label} — \`${image}\`"
    else
      echo "### ✅ ${label} — \`${image}\`"
    fi
    echo
    echo "| Severity | Count |"
    echo "| --- | ---: |"
    jq -r "${jq_counts}" "${file}" 2>/dev/null || true
    echo
    if [ -n "${rows}" ]; then
      echo "**Gated findings (CRITICAL/HIGH)**"
      echo
      echo "| Severity | ID | Package | Installed | Fixed in |"
      echo "| --- | --- | --- | --- | --- |"
      echo "${rows}"
    else
      echo "No CRITICAL/HIGH findings."
    fi
    echo
  } >> "${GITHUB_STEP_SUMMARY}"
}

report_trivy() {
  local file="$1" image="$2" godir="$3"

  echo "=============================================================================="
  echo " TRIVY — ${image}"
  echo "=============================================================================="

  jq -r "${JQ_PAD}"'
    ([.Results[]?.Packages[]?] | length) as $pkgs
    | [ .Results[]?.Vulnerabilities[]? ] as $v
    | [ "  Tested \($pkgs) packages", "", "  Vulnerability breakdown:" ]
      + ( ["CRITICAL","HIGH","MEDIUM","LOW","UNKNOWN"]
          | map(. as $s
                | "    " + pad($s; 10)
                  + ($v | map(select((.Severity // "UNKNOWN") == $s)) | length | tostring)) )
    | join("\n")
  ' "${file}"

  echo
  echo "--- CRITICAL/HIGH detail (gated) ---------------------------------------------"
  jq -r "${JQ_PAD}"'
    [ .Results[]? as $r
      | ($r.Vulnerabilities // [])[]
      | select(.Severity == "CRITICAL" or .Severity == "HIGH")
      | { sev: .Severity,
          id:  .VulnerabilityID,
          typ: ($r.Type // "-"),
          pkg: .PkgName,
          cur: (.InstalledVersion // "-"),
          fix: (if (.FixedVersion // "") == "" then "NO FIX AVAILABLE" else .FixedVersion end) } ]
    | if length == 0 then "  No CRITICAL/HIGH vulnerabilities."
      else header
           + ( sort_by(.sev, .typ, .pkg) | map(line(.sev; .id; .typ; .pkg; .cur; .fix)) )
           + [ "", "Total CRITICAL/HIGH: \(length)" ]
           | join("\n")
      end
  ' "${file}"

  echo
  echo "--- GO TOOLCHAIN (stdlib, any severity — gated) ------------------------------"
  jq -r --arg godir "${godir}" '
    [ .Results[]?.Vulnerabilities[]?
      | select(.PkgName == "stdlib")
      | { sev: .Severity,
          id:  .VulnerabilityID,
          cur: ((.InstalledVersion // "-") | ltrimstr("v")),
          fix: (if (.FixedVersion // "") == "" then "NO FIX AVAILABLE" else .FixedVersion end) } ]
    | if length == 0 then "  Clean. go.mod requests go \($godir)."
      else ( map("  \(.sev)  \(.id)  stdlib \(.cur)  ->  FIXED IN GO: \(.fix)")
             + [ "", "  ACTION: go.mod requests go \($godir). Set its \"go\" directive to: "
                     + ( map(.fix) | join(" / ") ) ] )
           | join("\n")
      end
  ' "${file}"

  echo
  echo "--- Suppressed by .trivyignore (NOT gated) -----------------------------------"
  jq -r '
    [ .Results[]?.ExperimentalModifiedFindings[]?
      | select(.Status == "ignored")
      | (.Finding // .) as $f
      | "  \($f.Severity)  \($f.VulnerabilityID)  \($f.PkgName) \($f.InstalledVersion)  (fix: \($f.FixedVersion // "none"))" ]
    | if length == 0 then "  (none)" else join("\n") end
  ' "${file}"
}

report_grype() {
  local file="$1" image="$2" godir="$3"

  echo "=============================================================================="
  echo " GRYPE — ${image}"
  echo "=============================================================================="

  jq -r "${JQ_PAD}"'
    [ .matches[]? ] as $v
    | [ "  Vulnerability breakdown:" ]
      + ( ["Critical","High","Medium","Low","Negligible","Unknown"]
          | map(. as $s
                | "    " + pad(($s | ascii_upcase); 12)
                  + ($v | map(select((.vulnerability.severity // "Unknown") == $s)) | length | tostring)) )
    | join("\n")
  ' "${file}"

  echo
  echo "--- CRITICAL/HIGH detail (gated) ---------------------------------------------"
  jq -r "${JQ_PAD}"'
    [ .matches[]?
      | select(.vulnerability.severity == "Critical" or .vulnerability.severity == "High")
      | { sev: (.vulnerability.severity | ascii_upcase),
          id:  .vulnerability.id,
          typ: (.artifact.type // "-"),
          pkg: .artifact.name,
          cur: (.artifact.version // "-"),
          fix: (if ((.vulnerability.fix.versions // []) | length) > 0
                then (.vulnerability.fix.versions | join(", "))
                elif (.vulnerability.fix.state // "") == "wont-fix"
                then "WONT FIX (upstream)"
                else "NO FIX AVAILABLE" end) } ]
    | if length == 0 then "  No CRITICAL/HIGH vulnerabilities."
      else header
           + ( sort_by(.sev, .typ, .pkg) | map(line(.sev; .id; .typ; .pkg; .cur; .fix)) )
           + [ "", "Total CRITICAL/HIGH: \(length)" ]
           | join("\n")
      end
  ' "${file}"

  echo
  echo "--- GO TOOLCHAIN (stdlib, any severity — gated) ------------------------------"
  jq -r --arg godir "${godir}" '
    [ .matches[]?
      | select(.artifact.name == "stdlib")
      | { sev: (.vulnerability.severity | ascii_upcase),
          id:  .vulnerability.id,
          cur: ((.artifact.version // "-") | ltrimstr("go")),
          fix: (if ((.vulnerability.fix.versions // []) | length) > 0
                then (.vulnerability.fix.versions | join(" / "))
                else "NO FIX AVAILABLE" end) } ]
    | if length == 0 then "  Clean. go.mod requests go \($godir)."
      else ( map("  \(.sev)  \(.id)  stdlib \(.cur)  ->  FIXED IN GO: \(.fix)")
             + [ "", "  ACTION: go.mod requests go \($godir). Set its \"go\" directive to: "
                     + ( map(.fix) | join(" / ") ) ] )
           | join("\n")
      end
  ' "${file}"

  echo
  echo "--- Suppressed by .grype.yaml (NOT gated) ------------------------------------"
  jq -r '
    [ .ignoredMatches[]?
      | select(.vulnerability.severity == "Critical" or .vulnerability.severity == "High")
      | "  \(.vulnerability.severity | ascii_upcase)  \(.vulnerability.id)  \(.artifact.name) \(.artifact.version)" ]
    | if length == 0 then "  (none)" else join("\n") end
  ' "${file}"
}

gate() {
  local trivy="$1" grype="$2"

  local trivy_ch grype_ch trivy_go grype_go failed=0
  trivy_ch=$(jq '[.Results[]?.Vulnerabilities[]?
    | select(.Severity == "CRITICAL" or .Severity == "HIGH")] | length' "${trivy}")
  grype_ch=$(jq '[.matches[]?
    | select(.vulnerability.severity == "Critical" or .vulnerability.severity == "High")] | length' "${grype}")
  trivy_go=$(jq '[.Results[]?.Vulnerabilities[]? | select(.PkgName == "stdlib")] | length' "${trivy}")
  grype_go=$(jq '[.matches[]? | select(.artifact.name == "stdlib")] | length' "${grype}")

  echo "Trivy CRITICAL/HIGH : ${trivy_ch}"
  echo "Grype CRITICAL/HIGH : ${grype_ch}"
  echo "Trivy Go stdlib     : ${trivy_go}"
  echo "Grype Go stdlib     : ${grype_go}"

  if [ "${trivy_ch}" -gt 0 ] || [ "${grype_ch}" -gt 0 ]; then
    echo "::error::Vulnerability gate failed — Trivy ${trivy_ch}, Grype ${grype_ch} CRITICAL/HIGH. Fixed versions are in the findings steps above."
    failed=1
  fi
  if [ "${trivy_go}" -gt 0 ] || [ "${grype_go}" -gt 0 ]; then
    echo "::error::Go toolchain gate failed — bump the 'go' directive in go.mod. The fixing Go version is in the GO TOOLCHAIN section above."
    failed=1
  fi

  [ "${failed}" -eq 0 ] || exit 1
  echo "Gate passed: no CRITICAL/HIGH findings and no Go stdlib findings."
}

alert() {
  local scanner="$1" file="$2" image="$3" context="${4:-}" url="${5:-}"

  if [ ! -f "${file}" ]; then
    echo "alert: ${file} missing — skipping." >&2
    return 0
  fi
  if ! command -v gh >/dev/null 2>&1; then
    echo "alert: gh is not available — skipping." >&2
    return 0
  fi
  if [ -z "${GH_TOKEN:-}${GITHUB_TOKEN:-}" ]; then
    echo "alert: no GitHub token in the environment — skipping." >&2
    return 0
  fi

  local repo="${GH_REPO:-${GITHUB_REPOSITORY:-}}"
  if [ -z "${repo}" ]; then
    echo "alert: GITHUB_REPOSITORY is not set — refusing to let gh infer a repository. Skipping." >&2
    return 0
  fi

  local has_issues
  has_issues=$(gh api "repos/${repo}" --jq '.has_issues' 2>/dev/null || echo "")
  if [ "${has_issues}" != "true" ]; then
    echo "::warning::Issues are disabled on ${repo}, so the vulnerability alert cannot be filed and Slack will not be notified. Enable Issues on the repository, or switch to the webhook option. The gate result itself is unaffected."
    return 0
  fi

  local critical high label
  case "${scanner}" in
    trivy)
      label="Trivy"
      critical=$(jq '[.Results[]?.Vulnerabilities[]? | select(.Severity == "CRITICAL")] | length' "${file}" 2>/dev/null || echo 0)
      high=$(jq     '[.Results[]?.Vulnerabilities[]? | select(.Severity == "HIGH")]     | length' "${file}" 2>/dev/null || echo 0)
      ;;
    grype)
      label="Grype"
      critical=$(jq '[.matches[]? | select(.vulnerability.severity == "Critical")] | length' "${file}" 2>/dev/null || echo 0)
      high=$(jq     '[.matches[]? | select(.vulnerability.severity == "High")]     | length' "${file}" 2>/dev/null || echo 0)
      ;;
    *) echo "alert: unknown scanner '${scanner}' — skipping." >&2; return 0 ;;
  esac

  case "${critical}" in ''|*[!0-9]*) critical=0 ;; esac
  case "${high}"     in ''|*[!0-9]*) high=0 ;; esac

  local marker="<!-- vuln-alert:${scanner}:${image} -->"

  gh label create vulnerability-alert --repo "${repo}" \
    --color B60205 --description "Opened automatically by a Trivy/Grype gate failure" \
    >/dev/null 2>&1 || true

  local existing=""
  existing=$(gh issue list --repo "${repo}" --state open --label vulnerability-alert \
               --limit 100 --json number,body \
               --jq "[.[] | select(.body | contains(\"${marker}\")) | .number] | sort | .[]" \
               2>/dev/null) || existing=""

  if [ "${critical}" -eq 0 ] && [ "${high}" -eq 0 ]; then
    echo "alert: ${label} found no CRITICAL/HIGH on ${image} — nothing to alert."
    local n state
    for n in ${existing}; do
      state=$(gh issue view "${n}" --repo "${repo}" --json state --jq .state 2>/dev/null || echo "")
      [ "${state}" = "OPEN" ] || continue
      echo "alert: closing #${n} — the finding is gone."
      gh issue comment "${n}" --repo "${repo}" \
        --body "✅ ${label} now reports no CRITICAL/HIGH on \`${image}\`. Closing. ([run](${url}))" \
        >/dev/null 2>&1 || echo "::warning::could not comment on #${n}"
      gh issue close "${n}" --repo "${repo}" >/dev/null 2>&1 \
        || echo "::warning::could not close #${n}"
    done
    return 0
  fi

  local summary=""
  [ "${critical}" -gt 0 ] && summary="${critical} Critical"
  if [ "${high}" -gt 0 ]; then
    [ -n "${summary}" ] && summary="${summary}, "
    summary="${summary}${high} High"
  fi

  local heading suffix=""
  if [ -n "${context}" ]; then
    heading="${label} Scan Failed (${context})"
    [ "${context}" = "Build-time" ] && suffix=" (newly built)"
  else
    heading="${label} Scan Failed"
  fi

  local title="🚨 ${heading} — ${summary} in ${image}"
  local body
  body=$(printf '%s\n\n**%s**\n\n* Image: `%s`%s\n* Found **%s** vulnerabilities\n\nPer-CVE detail, fixed versions and the suppression list are in the workflow run — deliberately not repeated here, see the note in `scripts/scan-report.sh`.\n\n📎 [View the %s report](%s)\n\nThis issue closes itself when a later scan of the same image comes back clean.\n' \
           "${marker}" "${heading}" "${image}" "${suffix}" "${summary}" "${label}" "${url}")

  if [ -n "${existing}" ]; then
    local oldest
    oldest=$(printf '%s\n' ${existing} | sed -n '1p')
    echo "alert: #${oldest} is already open for ${label}/${image} — commenting instead of opening another."
    gh issue comment "${oldest}" --repo "${repo}" \
      --body "🚨 Still failing: **${summary}** in \`${image}\`. ([run](${url}))" \
      >/dev/null 2>&1 || echo "::warning::could not comment on #${oldest}"
    return 0
  fi

  echo "alert: opening an issue — ${title}"
  if gh issue create --repo "${repo}" --title "${title}" --body "${body}" \
       --label vulnerability-alert >/dev/null 2>&1
  then
    echo "alert: issue opened."
  else
    echo "::warning::Could not open the alert issue for ${label}. The scan result itself is unaffected — see the gate step."
  fi
  return 0
}

command -v jq >/dev/null || die "jq is required"

case "${1:-}" in
  report)
    scanner="${2:-}"; file="${3:-}"; image="${4:-unknown image}"; gomod="${5:-go.mod}"
    [ -n "${file}" ] || die "usage: $0 report <trivy|grype> <report.json> <image-ref> [go.mod]"
    [ -f "${file}" ] || die "${file} missing — the scan step did not produce a report"
    godir=$(go_directive "${gomod}")
    case "${scanner}" in
      trivy) report_trivy "${file}" "${image}" "${godir}" ;;
      grype) report_grype "${file}" "${image}" "${godir}" ;;
      *)     die "unknown scanner '${scanner}' (expected trivy or grype)" ;;
    esac
    step_summary "${scanner}" "${file}" "${image}"
    ;;
  gate)
    [ -f "${2:-}" ] || die "usage: $0 gate <trivy.json> <grype.json>"
    [ -f "${3:-}" ] || die "usage: $0 gate <trivy.json> <grype.json>"
    gate "$2" "$3"
    ;;
  alert)
    scanner="${2:-}"; file="${3:-}"; image="${4:-unknown image}"
    context="${5:-}"; url="${6:-}"
    if [ -z "${scanner}" ] || [ -z "${file}" ]; then
      echo "alert: usage: $0 alert <trivy|grype> <report.json> <image-ref> [context] [run-url]" >&2
      exit 0
    fi
    alert "${scanner}" "${file}" "${image}" "${context}" "${url}"
    ;;
  *)
    die "usage: $0 {report <trivy|grype> <report.json> <image-ref> [go.mod] | gate <trivy.json> <grype.json> | alert <trivy|grype> <report.json> <image-ref> [context] [run-url]}"
    ;;
esac
