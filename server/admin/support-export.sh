#!/usr/bin/env bash
# sudo /opt/fnkc-ctl-sh/fnkc-ctl admin support-export [--since <time>] [--identifiers] [--json]
# Summarize the system journal using only fields and values intended for support.
# Ported from positron-remote ctl/src/journal.ts (supportExport).
set -euo pipefail
shopt -s inherit_errexit

FNKC_LIB="${FNKC_LIB:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../lib" && pwd)}"
# shellcheck source=server/lib/core.sh
source "$FNKC_LIB/core.sh"
# shellcheck source=server/lib/grammar.sh
source "$FNKC_LIB/grammar.sh"
# shellcheck source=server/lib/journal.sh
source "$FNKC_LIB/journal.sh"

usage='usage: sudo /opt/fnkc-ctl-sh/fnkc-ctl admin support-export [--since <time>] [--identifiers] [--json]'
since=-1d identifiers=false json=false
while (($#)); do
  case "$1" in
    --since)
      (($# >= 2)) || die "$usage"
      since="$2"
      shift
      ;;
    --since=*) since="${1#*=}" ;;
    --identifiers) identifiers=true ;;
    --json) json=true ;;
    *) die "$usage" ;;
  esac
  shift
done
# A single value for journalctl, including relative times such as -7d.
if [[ "$since" == --* ]] || ! is_match '[[:print:]]{1,128}' "${since#-}" 128; then
  die 'invalid --since: expected a journalctl timestamp such as today or -7d'
fi

version=''
[[ ! -f "$FNKC_LIB/../VERSION" ]] || version="$(head -c 64 -- "$FNKC_LIB/../VERSION")"
is_match '[0-9A-Za-z][0-9A-Za-z.+-]*' "$version" 64 || version=0.0.0-unknown

journal_dir="$(mktemp -d)" || die 'cannot create a temporary directory'
cleanup() { rm -rf -- "$journal_dir"; }
on_exit cleanup
trap 'exit 130' INT
trap 'exit 143' TERM
limit=$((256 * 1024 * 1024))
journal_status=0
timeout 60 journalctl -q --no-pager -t "$FNKC_JOURNAL_TAG" -o json "--since=$since" 2>"$journal_dir/error" |
  head -c "$((limit + 1))" >"$journal_dir/raw" || journal_status=$?
size="$(wc -c <"$journal_dir/raw")"
((size <= limit)) || die 'journal exceeds 256 MiB: choose a shorter range with --since'
if ((journal_status != 0)); then
  error="$(tail -n 1 -- "$journal_dir/error")"
  die "journalctl failed: ${error:-exit $journal_status}"
fi

# The request name is logged before validation. Only known commands belong in a redacted report.
commands="${FNKC_REQUESTS[*]} --help admin-add-user admin-remove-user admin-remove-project admin-stop-all admin-record-image install-probe install rollback switch-recovery"
jq -nRr --arg ctl "$version" --arg since "$since" --argjson identifiers "$identifiers" --argjson json "$json" \
  --arg commands "$commands" '
  # journald can represent a message as UTF-8 bytes. Reject invalid or incomplete sequences.
  def decode_bytes:
    reduce .[] as $byte ({left: 0, chars: []};
      if ($byte | type) != "number" or ($byte | floor) != $byte or $byte < 0 or $byte > 255 then error("byte")
      elif .left > 0 then
        if $byte < 128 or $byte > 191 then error("continuation byte")
        else .code = (.code * 64 + $byte - 128) | .left -= 1
        | if .left > 0 then .
          elif .code < .minimum or (.code >= 55296 and .code <= 57343) or .code > 1114111 then error("codepoint")
          else .chars += [.code] end
        end
      elif $byte < 128 then .chars += [$byte]
      elif $byte >= 194 and $byte <= 223 then .left = 1 | .code = ($byte - 192) | .minimum = 128
      elif $byte >= 224 and $byte <= 239 then .left = 2 | .code = ($byte - 224) | .minimum = 2048
      elif $byte >= 240 and $byte <= 244 then .left = 3 | .code = ($byte - 240) | .minimum = 65536
      else error("leading byte") end)
    | select(.left == 0) | .chars | implode;

  def parse_line:
    "(?<key>[A-Za-z][A-Za-z0-9_-]*)=(?<value>\"(?:[^\"\\\\[:cntrl:]]|\\\\.)*\"|[^[:space:]\"[:cntrl:]]+)" as $field
    | select(test("\\A" + $field + "(?: " + $field + ")*\\z"))
    | [match($field; "g") | .captures | map({key: .name, value: .string}) | from_entries
       | .value |= (if startswith("\"") then fromjson else . end)]
    | from_entries;

  def category($fields):
    if $fields.result != "error" then {}
    else {category: (
      if ($fields.code // "" | test("\\A(?:image-missing|checkout-pins|quota|capacity|busy|incompatible|unknown-command|image-rejected|provenance-refused|replacement-not-ready)\\z")) then $fields.code
      else ($fields.error // "")
      | if test("unknown agent command") then "unknown-command"
        elif test("project quota reached|memory budget exceeded") then "quota"
        elif test("admits no project starts|host capacity") then "capacity"
        elif test("operation is busy|timed out waiting for") then "busy"
        elif test("incompatible protocol") then "incompatible"
        elif test("image upload: .*(does not match|wrong size)") then "image-rejected"
        elif test("provenance verification failed|manifest sent for .* does not match its digest") then "provenance-refused"
        else "other" end
      end)}
    end;

  def redact($fields):
    "[0-9]+\\.[0-9]+\\.[0-9]+[A-Za-z0-9.+-]*" as $version
    | "true|false" as $flag
    | {
        result: "ok|error", ms: "[0-9]{1,12}", client: $version, positron: $version, ctl: $version,
        created: $flag, updatePending: $flag, lostWork: $flag
      } as $patterns
    | (if $fields.command == null then {}
      elif ($commands | split(" ") | index($fields.command)) != null then {command: $fields.command}
      else {command: "other"} end)
    + ($patterns | to_entries | map(
        .key as $key | .value as $pattern | $fields[$key]
        | strings | select(length <= 64 and test("\\A(?:" + $pattern + ")\\z"))
        | {key: $key, value: .}
      ) | from_entries)
    | if ($fields.warnings // "") == "" then . else .warnings = ($fields.warnings | split(" | ") | length) end;

  def report_record($fields):
    ((try (.__REALTIME_TIMESTAMP | tonumber) catch null) // 0) as $micros
    | (if $micros > 0 then
         (try ($micros / 1000000 | floor | strftime("%Y-%m-%dT%H:%M:%SZ")) catch null) as $time
         | if $time == null then {} else {time: $time} end
       else {} end)
    + (if $identifiers then $fields else redact($fields) end)
    + category($fields);

  def text_line:
    to_entries | map(.key + "=" + (.value | tostring
      | if test("\\A[!-~]+\\z") and (test("[\"=\\\\]") | not) then . else tojson end))
    | join(" ");

  reduce (inputs | fromjson? | objects | select(.MESSAGE | type == "string" or type == "array")) as $entry
    ({ctl: $ctl, since: $since, identifiers: $identifiers, skipped: 0, requests: []};
      (try ($entry.MESSAGE | if type == "array" then decode_bytes else . end | parse_line) // null) as $fields
      | if $fields == null then .skipped += 1 else .requests += [$entry | report_record($fields)] end)
  | if $json then .
    else "# fnkc-ctl support export: fnkc-ctl \(.ctl), since \(.since); \(.requests | length) request(s)"
      + (if .skipped > 0 then ", \(.skipped) line(s) of another format left out" else "" end)
      + (if $identifiers then "; WITH users, addresses, projects and messages: review before sharing"
         else "; users, addresses, projects, images and messages omitted" end),
      (.requests[] | text_line)
    end
' "$journal_dir/raw"
if [[ "$identifiers" == true ]]; then
  log warning 'this export names users, addresses and projects and quotes messages: review it before sharing'
fi
