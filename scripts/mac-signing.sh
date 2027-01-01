# Shared by the scripts that sign for the Mac: `source` it. It sets and exports SIGN_IDENTITY, the SHA-1 of the
# certificate to sign with, unless that is set already.
#
# Never the certificate's name: codesign garbles the letters in it that are not plain English ("no identity
# found"), and two certificates can have the same name.

# The valid Developer ID certificate of the team that lasts longest, as its SHA-1. Prints nothing if there is none.
newest_certificate() {
  local team="CCJP95ZXG4" valid hash pem ends best="" best_ends=0
  valid="$(security find-identity -v -p codesigning | awk -v team="($team)" '/Developer ID Application/ && index($0, team) {print $2}')"
  for hash in $valid; do
    pem="$(security find-certificate -a -Z -p -c "($team)" | awk -v want="$hash" '/^SHA-1 hash:/ {on = ($3 == want)} on && !/^SHA/')"
    ends="$(LC_ALL=C date -j -f "%b %e %T %Y %Z" "$(openssl x509 -noout -enddate <<<"$pem" | cut -d= -f2)" +%s)"
    if (( ends > best_ends )); then best="$hash"; best_ends="$ends"; fi
  done
  echo "$best"
}

SIGN_IDENTITY="${SIGN_IDENTITY:-$(newest_certificate)}"
if [[ -z "$SIGN_IDENTITY" ]]; then
  echo "No valid Developer ID Application certificate for team CCJP95ZXG4 in the keychain." >&2
  exit 1
fi
export SIGN_IDENTITY
