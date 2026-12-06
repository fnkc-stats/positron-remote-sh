# shellcheck shell=bash
# Enrolled SSH public keys. Source grammar.sh before this file.

# enrolled_key <keys-dir> <validated-user>: read a bounded, trimmed public key into GRAMMAR_VALUE.
# On failure, return 1 with the reason in GRAMMAR_ERROR.
enrolled_key() {
  local file="$1/$2.pub" key bytes="${FNKC_MAX[sshkey]}"
  if [[ ! -f "$file" || ! -r "$file" ]] || ! key="$(head -c "$((bytes + 1))" -- "$file" 2>/dev/null)"; then
    # shellcheck disable=SC2034 # results the callers read
    GRAMMAR_VALUE='' GRAMMAR_ERROR="no SSH key for user '$2' on this host"
    return 1
  fi
  key="${key#"${key%%[![:space:]]*}"}"
  key="${key%"${key##*[![:space:]]}"}"
  grammar_value sshkey "$key"
}
