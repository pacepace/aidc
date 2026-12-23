#!/usr/bin/env bash
# Unit test for k8s_has_vap (scripts/k8s/lib.sh): whether the cluster has
# ValidatingAdmissionPolicy, asked up to three times so one incomplete discovery answer (right
# after objects are made) does not stop a user's setup. kubectl is a stub that answers from a
# script of replies.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AIDC_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
SCRATCH="$AIDC_ROOT/tests/scratch/k8s-vap-$$"
PASS=0
FAIL=0
trap 'rm -rf "$SCRATCH"' EXIT; trap 'exit 130' INT; trap 'exit 143' TERM
mkdir -p "$SCRATCH/bin" "$SCRATCH/home"
eq() { if [ "$2" = "$3" ]; then echo "  PASS: $1"; PASS=$((PASS + 1)); else echo "  FAIL: $1 (want '$2', got '$3')"; FAIL=$((FAIL + 1)); fi; }

# kubectl: the Nth call answers line N of $K_REPLIES ("yes": the policy resource is listed;
# "no": only the webhook ones), and the last line for every call after.
cat > "$SCRATCH/bin/kubectl" <<'STUB_VAP_KUBECTL_x176'
#!/usr/bin/env bash
n=$(( $(cat "$K_COUNT" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$K_COUNT"
r=$(sed -n "${n}p" "$K_REPLIES"); [ -n "$r" ] || r=$(tail -n1 "$K_REPLIES")
echo "mutatingwebhookconfigurations.admissionregistration.k8s.io"
[ "$r" = yes ] && echo "validatingadmissionpolicies.admissionregistration.k8s.io"
echo "validatingwebhookconfigurations.admissionregistration.k8s.io"
STUB_VAP_KUBECTL_x176
chmod +x "$SCRATCH/bin/kubectl"
export HOME="$SCRATCH/home" AIDC_SCRIPTS="$AIDC_ROOT/scripts" K_COUNT="$SCRATCH/count" \
    K_REPLIES="$SCRATCH/replies" AIDC_K8S_DISCOVERY_RETRY_SLEEP=0
# shellcheck source=lib/stub-tools.sh
. "$SCRIPT_DIR/lib/stub-tools.sh"
stub_tools "$SCRATCH/bin"
# shellcheck source=../../scripts/k8s/lib.sh
. "$AIDC_ROOT/scripts/k8s/lib.sh"

ask() { printf '%s\n' "$@" > "$K_REPLIES"; rm -f "$K_COUNT"; if k8s_has_vap; then echo yes; else echo no; fi; }
calls() { cat "$K_COUNT"; }

eq "listed at once: yes" yes "$(ask yes)"
eq "...asked once" 1 "$(calls)"
eq "missing in the first answer, listed in the second: yes (one stale answer does not stop a setup)" yes "$(ask no yes)"
eq "...asked twice" 2 "$(calls)"
eq "never listed: no" no "$(ask no)"
eq "...after three tries, no more" 3 "$(calls)"

echo
echo "passed: ${PASS}  failed: ${FAIL}"
[ "$FAIL" -eq 0 ]
