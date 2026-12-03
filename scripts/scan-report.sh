#!/usr/bin/env bash
#
# Shared vulnerability report + gate for the RDODCP-1463 workflows.
#
# Both ci.yml (build only) and release.yml (build + publish) call this, so the
# gate that blocks a PR is byte-for-byte the gate that blocks a publish. Keeping
# it in one file is the point: a release path with its own copy of this logic
# will eventually drift from CI and ship an image CI would have rejected.
#
# Usage:
#   scan-report.sh report trivy <trivy.json> <image-ref> [go.mod]
#   scan-report.sh report grype <grype.json> <image-ref> [go.mod]
#   scan-report.sh gate   <trivy.json> <grype.json>
#   scan-report.sh alert  <trivy|grype> <report.json> <image-ref> [context] [run-url]
#
# Gating policy:
#   * any CRITICAL or HIGH finding, from either scanner
#   * any Go stdlib finding at ANY severity. Go stdlib CVEs are published
#     without a CVSS score, so both scanners label them UNKNOWN and a plain
#     CRITICAL/HIGH filter drops them silently. Remediation is a one-line bump
#     of the "go" directive in go.mod, so there is no reason to tolerate them.
#
# Run it locally against saved reports exactly as CI does — no runner needed.

set -euo pipefail

die() { echo "scan-report: $*" >&2; exit 2; }

# Shared jq prelude: fixed-width column padding, so Trivy and Grype print in
# one identical format.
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

# --------------------------------------------------------- step summary ------
#
# T11 / Q6, the no-secret branch. We do NOT post to Slack from the workflow;
# the channel is subscribed through Slack's GitHub app instead, which holds no
# credential in this repository. The cost of that choice is that the Slack card
# carries no severity counts -- the app's message format is fixed and a
# workflow cannot add content to it.
#
# This recovers most of that. GitHub renders $GITHUB_STEP_SUMMARY at the top of
# the run page, which is exactly where the Slack card's link lands. So the
# counts are one click from the notification instead of inside it.
#
# Writes nothing outside Actions: GITHUB_STEP_SUMMARY is unset locally.
step_summary() {
  local scanner="$1" file="$2" image="$3"

  [ -n "${GITHUB_STEP_SUMMARY:-}" ] || return 0
  [ -f "${file}" ] || return 0

  local label jq_counts jq_rows
  case "${scanner}" in
    trivy)
      label="Trivy"
      # `. as $s` is required: inside the inner map(), `.` is rebound to the
      # vulnerability object, so `== .` would compare a severity to itself and
      # every count would come out 0.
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

  # ADO parity: its "Check Trivy Vulnerabilities" task printed the package count
  # and a count per severity. Everything below CRITICAL/HIGH is informational;
  # only CRITICAL/HIGH (and Go stdlib, any severity) gate the build.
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

  # Grype's JSON lists only matched packages, not the whole SBOM, so there is no
  # honest "tested N packages" figure here — only the per-severity counts.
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

# ------------------------------------------------------------------ alert ----
#
# T11 / Q6 — alerting with NO REPOSITORY SECRET.
#
# ADO posts to Slack from a SLACK_WEBHOOK_URL in its `slack-secrets` variable
# group, ONLY when a scanner found CRITICAL/HIGH, with the counts inline. We
# want that behaviour on a PUBLIC repo without carrying the webhook.
#
# Slack's GitHub app is the no-secret channel, but subscribing to `workflows`
# does not reproduce ADO: it has no documented failure-only filter, so it posts
# a card on every run (ADO posts on none), and its message format is fixed so
# it cannot carry counts or the image name.
#
# So we do not notify on the RUN. We open an ISSUE, and let the app's `issues`
# feature — which is on by DEFAULT — carry it to Slack. An issue only exists if
# we create one, so:
#
#     no CRITICAL/HIGH  ->  no issue   ->  Slack is silent     (ADO parity)
#     CRITICAL/HIGH     ->  an issue   ->  Slack gets the title
#
# and because WE write the title, the counts and the image name travel with it.
# All of that runs on GITHUB_TOKEN with `issues: write`. Nothing to rotate,
# nothing to leak, and forks inherit a workflow that needs no secret.
#
# PUBLIC-REPO DISCLOSURE. The issue is public. It deliberately carries only
# what ADO's Slack message already carries -- severity COUNTS and the image
# reference -- and no CVE identifiers. The per-CVE detail stays in the run log,
# the job summary and the SARIF, all of which are already public under this
# model (the threat model's whole premise is that a customer can read the build
# and the scan). This keeps the alert from being a more discoverable, indexable
# restatement of which unpatched CVEs are in the shipped image.
#
# RE-ALERT POLICY. One open issue per scanner per image, identified by a marker
# in the body. While it is open, later findings COMMENT on it instead of
# opening another, so a CVE that stays unfixed does not produce four issues a
# day from the rescan. When a later scan comes back clean, the issue is closed
# with a comment -- which the app also reports, so the channel sees the
# resolution as well as the alarm. ADO re-posted every night and never said
# when it stopped.
#
# This function NEVER fails the caller. Alerting is not a gate: `gate` has
# already decided by the time this runs. A GitHub API hiccup must not turn a
# passing build red, nor a failing build green.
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

  # ---------------------------------------------------------------------
  # PIN THE REPOSITORY. This is not belt-and-braces, it is the fix for a
  # real incident found while testing this function.
  #
  # `gh issue create` with no --repo infers the repo from the checkout, and
  # when the inferred repo is a FORK WITH ISSUES DISABLED it silently
  # REDIRECTS to the upstream parent and files the issue there. Testing this
  # against a fork with Issues disabled opened an issue on the public
  # that upstream tracker. A fork with
  # has_issues=false, so without this every vulnerability alert would have
  # been published to a third party's public tracker.
  #
  # So: every gh call below passes --repo explicitly, and we refuse outright
  # rather than let anything infer a target.
  # ---------------------------------------------------------------------
  local repo="${GH_REPO:-${GITHUB_REPOSITORY:-}}"
  if [ -z "${repo}" ]; then
    echo "alert: GITHUB_REPOSITORY is not set — refusing to let gh infer a repository. Skipping." >&2
    return 0
  fi

  local has_issues
  has_issues=$(gh api "repos/${repo}" --jq '.has_issues' 2>/dev/null || echo "")
  if [ "${has_issues}" != "true" ]; then
    echo "::warning::Issues are disabled on ${repo}, so the vulnerability alert cannot be filed and Slack will not be notified. Enable Issues on the repository, or switch T11 to the webhook option. The gate result itself is unaffected."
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

  # The dedup key. Kept out of the title so that changing counts does not open
  # a second issue for the same scanner and image.
  local marker="<!-- vuln-alert:${scanner}:${image} -->"

  # The label must exist before it can be filtered on OR attached, so create
  # it first and idempotently.
  gh label create vulnerability-alert --repo "${repo}" \
    --color B60205 --description "Opened automatically by a Trivy/Grype gate failure" \
    >/dev/null 2>&1 || true

  # Collect EVERY open issue carrying this marker, not just one.
  #
  # Two things learned by testing, both encoded here:
  #
  #   1. No `| head -1`. With `set -o pipefail`, head closing the pipe sends
  #      SIGPIPE to gh, the pipeline exits non-zero, and the `|| existing=""`
  #      fallback discards a result that WAS found -- so every run opened a
  #      duplicate. jq does the limiting instead.
  #   2. GitHub's issue list is eventually consistent: an issue created
  #      seconds earlier may not appear yet, which can still produce a
  #      duplicate. At this workflow's real cadence (6h) that cannot happen,
  #      but the close path below handles ALL matches rather than one, so any
  #      duplicate that does appear is cleaned up on the next clean scan
  #      instead of lingering.
  local existing=""
  existing=$(gh issue list --repo "${repo}" --state open --label vulnerability-alert \
               --limit 100 --json number,body \
               --jq "[.[] | select(.body | contains(\"${marker}\")) | .number] | sort | .[]" \
               2>/dev/null) || existing=""

  # ---- clean scan: close anything still open, then stop --------------------
  if [ "${critical}" -eq 0 ] && [ "${high}" -eq 0 ]; then
    echo "alert: ${label} found no CRITICAL/HIGH on ${image} — nothing to alert."
    local n state
    for n in ${existing}; do
      # Re-read the issue itself rather than trusting the list, which lags by
      # a few seconds. Without this a back-to-back clean scan "closes" an
      # already-closed issue and posts a second resolution comment to Slack.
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

  # ---- ADO's exact phrasing: "*N* Critical, *M* High", zero counts omitted --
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
    # Comment on the oldest; any duplicate gets closed by the next clean scan.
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
    # Same data, rendered into the run page. No-op outside Actions.
    step_summary "${scanner}" "${file}" "${image}"
    ;;
  gate)
    [ -f "${2:-}" ] || die "usage: $0 gate <trivy.json> <grype.json>"
    [ -f "${3:-}" ] || die "usage: $0 gate <trivy.json> <grype.json>"
    gate "$2" "$3"
    ;;
  alert)
    # Deliberately tolerant: a bad invocation warns and exits 0. See alert().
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
