#!/bin/bash
# Domain list watch (see GLOSSARY.md): reload the Domain list by itself when the operator's *.lst files change, by
# asking dnsdist the question an operator would (reload.domainlist.sniexit.local). Publication, the retry of a failed
# publication and the proxies' follow-up (allowed-clients.sh reloads nginx and checks that it adopted the map) are the
# manual reload's own, so the two cannot differ.
#   - It watches what the loader reads: DIR/*.lst and DIR/*/*.lst (top level = Default exit, folders = Exits;
#     ADR-0006) and the folder names, since adding or removing a folder changes the outcome even with no list in it.
#     Hidden files are no lists. A cheap snapshot (names, permissions, content hashes) of them is taken every poll;
#     content is compared, not timestamps, so an edit that keeps the size (and the second) is seen.
#   - A change counts once it is stable: unchanged for two polls in a row. Further edits meanwhile restart the wait,
#     so a burst (an editor's temporary files, a sync of many lists) ends in one reload. A burst that never pauses is
#     reloaded anyway after MAX_WAIT polls. A change that is undone before it is stable reloads nothing. Idle polls
#     only read files: they never reload and never write.
#   - Acknowledgement: a reload that dnsdist answered proves nothing about WHICH files it read: dnsdist reads them
#     when it handles the request, so an edit and its undo in between are invisible to snapshots taken before and
#     after. dnsdist therefore writes, with every published list, a record of the exact bytes it parsed
#     (/run/sniexit/domainlist.read, see dnsdist.conf). The watch compares that record with the files: they match, or
#     the active list is not what the files say and it asks again once the files have rested. So a stable state of the
#     files is always eventually the active list, whatever happened in between, and a match costs no request. The
#     check runs when the files or the record changed (a manual reload or dnsdist's own retry replaces the record too).
#     Lists in a folder that is no running Exit are not read, so they are not compared; a list dnsdist could not read
#     (the record says so, from its own attempt) is not compared either: its permissions are part of the snapshot, so
#     fixing them reloads.
#   - A failed request is repeated every 5 s with the files as they are then, until dnsdist accepts it and its record
#     matches; the failure and the recovery are each logged once per outage. dnsdist retries a failed publication on
#     its own as well. A record that stays different from unchanged files is logged once and retried every 5 s.
# DOMAIN_LIST_WATCH=0 turns it off (only the manual reload applies then). The directory is the one dnsdist.conf loads;
# there is no override. Normal timing: DNS follows 1-2 s after the last edit, the proxies about 5 s later. That is
# a target, not a bound: a slow or failing nginx reload is retried 5 s later (allowed-clients.sh), so adoption can
# take 5 s longer per failed attempt.
set -u
export LC_ALL=C   # byte lengths and a fixed sort order, as in the record
DIR=/etc/sniexit/domains.d
RECORD=/run/sniexit/domainlist.read     # written by dnsdist next to the map it describes
MAP=/run/sniexit/domains.nginx          # the published map; its first line is the generation marker the record repeats
READY=/run/sniexit/domainlist-watch.ready   # tells supervisor.sh that the baseline below exists
POLL=1
RETRY=5          # seconds between attempts after a failed request
MAX_WAIT=10      # polls a burst may keep postponing the reload
log() { echo "[domainlist-watch] $*"; }

if [ "${DOMAIN_LIST_WATCH:-1}" = 0 ]; then   # stay alive: the supervisor stops the container if a component exits
  touch "$READY"
  log "automatic reload is off (DOMAIN_LIST_WATCH=0); reload with: dig @127.0.0.1 reload.domainlist.sniexit.local"
  exec sleep infinity
fi

# snapshot: one line per folder and list, in glob order: "D <path>" or "F <mode> <sha256> <path>". An unreadable
# file has no sum ("-"): the loader warns about it itself.
snapshot() {
  local files dirs f line
  declare -A mode=() sum=()
  shopt -s nullglob
  dirs=("$DIR"/*/)
  files=("$DIR"/*.lst "$DIR"/*/*.lst)
  shopt -u nullglob
  for f in "${dirs[@]}"; do echo "D ${f%/}"; done
  [ "${#files[@]}" -gt 0 ] || return 0
  while IFS= read -r line; do mode[${line#* }]=${line%% *}; done < <(stat -L -c '%a %n' -- "${files[@]}" 2>/dev/null)
  while IFS= read -r line; do sum[${line:66}]=${line:0:64}; done < <(sha256sum -- "${files[@]}" 2>/dev/null)
  for f in "${files[@]}"; do
    [ -z "${mode[$f]+x}" ] || echo "F ${mode[$f]} ${sum[$f]:--} $f"
  done
}

# path_of <snapshot line>: the path, which follows "D " or "F <mode> <sha256> ".
path_of() {
  local rest
  case $1 in
    D\ *) echo "${1#D }" ;;
    *) rest=${1#F }; rest=${rest#* }; echo "${rest#* }" ;;
  esac
}

# describe <old snapshot> <new snapshot>: what changed, by name relative to DIR, for the log.
describe() {
  local -A old=() new=()
  local line key added='' changed='' removed='' out=''
  while IFS= read -r line; do [ -z "$line" ] || { key=$(path_of "$line"); old[$key]=$line; }; done <<<"$1"
  while IFS= read -r line; do [ -z "$line" ] || { key=$(path_of "$line"); new[$key]=$line; }; done <<<"$2"
  while IFS= read -r key; do
    [ -n "$key" ] || continue
    if [ -z "${old[$key]+x}" ]; then added+="${added:+, }${key#"$DIR"/}"
    elif [ "${old[$key]}" != "${new[$key]}" ]; then changed+="${changed:+, }${key#"$DIR"/}"; fi
  done < <(printf '%s\n' "${!new[@]}" | sort)
  while IFS= read -r key; do
    [ -z "$key" ] || [ -n "${new[$key]+x}" ] || removed+="${removed:+, }${key#"$DIR"/}"
  done < <(printf '%s\n' "${!old[@]}" | sort)
  [ -z "$added" ] || out+="added: $added"
  [ -z "$changed" ] || out+="${out:+; }changed: $changed"
  [ -z "$removed" ] || out+="${out:+; }removed: $removed"
  printf '%s' "${out//[^[:print:]]/}"   # (not tr: busybox's tr has no [:print:])
}

# record_key: identifies the record file as published (a rename gives it a new inode); empty without a record.
record_key() { stat -c '%i %Y %s' "$RECORD" 2>/dev/null; }

# matches: does dnsdist's record (the exact bytes of the lists its last load parsed) describe the files as they are
# now? Status 0 yes; 1 no, with the first difference in $why. The record's layout is in dnsdist.conf (buildRecord).
# The record is written by dnsdist (its own user) and read here as root: nothing in it is trusted. A byte count is
# checked to be a canonical decimal number that fits in what is left of the file BEFORE it reaches any arithmetic
# (bash evaluates operands of $(( )) and [ -le ] as expressions, which can run commands), paths are only ever used as
# array keys and never as file names, and a record that is not the published map's own is never a match.
matches() {
  why=''
  local -A at=() len=() rdir=() seen=()
  local off size line rest path n f rel d sorted_now sorted_rec dirs files marker
  size=$(stat -c %s "$RECORD" 2>/dev/null) || { why="no record"; return 1; }
  [[ $size =~ ^[0-9]+$ ]] || { why="no record"; return 1; }
  marker=$(head -n1 "$RECORD")   # the first line is the generation marker of the map the record was written with
  [ -n "$marker" ] && [ "$marker" = "$(head -n1 "$MAP" 2>/dev/null)" ] || { why="the record is not of the published map"; return 1; }
  off=$(( ${#marker} + 1 ))
  while [ "$off" -lt "$size" ]; do
    line=$(tail -c +$((off + 1)) "$RECORD" | head -n1)
    off=$((off + ${#line} + 1))
    case $line in
      "D "*) rest=${line#D }; path=${rest% *}
             [ -n "$path" ] && [ "$path" != "$rest" ] || { why="malformed record"; return 1; }
             rdir[$path]=${rest##* } ;;
      "U "*) path=${line#U }; [ -n "$path" ] || { why="malformed record"; return 1; }
             at[$path]=U ;;
      "F "*) rest=${line#F }; n=${rest%% *}; path=${rest#* }
             [[ $n =~ ^(0|[1-9][0-9]{0,9})$ ]] && [ -n "$path" ] && [ "$path" != "$rest" ] || { why="malformed record"; return 1; }
             [ "$n" -le $((size - off - 1)) ] || { why="malformed record (a list is longer than the file)"; return 1; }
             at[$path]=$off len[$path]=$n; off=$((off + n + 1)) ;;
      *) why="malformed record"; return 1 ;;
    esac
  done
  shopt -s nullglob
  dirs=("$DIR"/*/)
  files=("$DIR"/*.lst "$DIR"/*/*.lst)
  shopt -u nullglob
  sorted_now=$(for d in "${dirs[@]}"; do d=${d%/}; echo "${d#"$DIR"/}"; done | sort)
  sorted_rec=$(printf '%s\n' "${!rdir[@]}" | sort)
  [ "$sorted_now" = "$sorted_rec" ] || { why="the folders differ"; return 1; }
  for f in "${files[@]}"; do
    rel=${f#"$DIR"/}
    case $rel in */*) d=${rel%%/*}; [ "${rdir[$d]:-}" = run ] || continue ;; esac   # not read by the loader
    [ -n "${at[$rel]:-}" ] || { why="$rel is not in the record"; return 1; }
    seen[$rel]=1
    [ "${at[$rel]}" = U ] && continue   # dnsdist could not read it: nothing to compare
    tail -c +$((${at[$rel]} + 1)) "$RECORD" | head -c "${len[$rel]}" | cmp -s - "$f" || { why="$rel differs"; return 1; }
  done
  for rel in "${!at[@]}"; do   # a list that was read and is gone now
    [ "${at[$rel]}" = U ] || [ -n "${seen[$rel]:-}" ] || { why="$rel is gone"; return 1; }
  done
  return 0
}

# reload_request: ask dnsdist to reload; succeeds only on its own answer (NOERROR, 127.0.0.7). A SERVFAIL means the
# list or its record could not be published: dnsdist retries by itself.
reload_request() {
  local out
  out=$(dig +time=2 +tries=1 @127.0.0.1 -p 5300 reload.domainlist.sniexit.local A 2>&1) || return 1
  grep -q 'status: NOERROR' <<<"$out" && grep -q '127\.0\.0\.7$' <<<"$out"
}

# The baseline is taken before dnsdist loads the lists: supervisor.sh starts dnsdist only after $READY exists, so an
# edit made during startup differs from the baseline and is reloaded; the record, once dnsdist has written it, catches
# the same. Until dnsdist has answered or written a record, a failed request is repeated quietly.
applied=$(snapshot)    # the snapshot the last acknowledged reload (or startup) was for
touch "$READY"
log "watching $DIR for Domain list changes (polling every ${POLL} s)"
up=''                  # set once dnsdist has answered or has written a record
candidate=$applied     # the newest snapshot, waiting to rest
announced=$applied     # the snapshot already named in the log
checked=''             # the record already compared with the files, while they were at $applied
waited=0 failing='' stuck='' next_try=0 why=''
while sleep "$POLL"; do
  now=$(snapshot) rkey=$(record_key)
  [ -z "$rkey" ] || up=1
  if [ "$now" != "$candidate" ]; then   # still moving: wait until it rests
    candidate=$now waited=$((waited + 1))
    [ "$waited" -lt "$MAX_WAIT" ] || waited=0   # never rests: go ahead anyway
    [ "$waited" -eq 0 ] || continue
  fi
  need=''
  if [ "$now" != "$applied" ]; then need=1
  elif [ -n "$rkey" ] && { [ "$rkey" != "$checked" ] || [ -n "$failing" ] || [ -n "$stuck" ]; }; then
    if matches; then
      checked=$rkey
      [ -z "$failing$stuck" ] || log "automatic Domain list reload works again (dnsdist's list matches the files)"
      failing='' stuck=''
    else need=1; fi
  fi
  [ -n "$need" ] || { waited=0; continue; }
  [ "$SECONDS" -ge "$next_try" ] || continue
  if [ "$now" != "$applied" ] && [ "$announced" != "$now" ]; then
    log "Domain list files changed ($(describe "$applied" "$now")); reloading"
    announced=$now
  elif [ "$now" = "$applied" ] && [ -z "$stuck$failing" ]; then
    log "dnsdist's list does not match the files ($why); reloading"
  fi
  if reload_request; then
    up=1 waited=0
    rkey=$(record_key); post=$(snapshot)
    log "reload requested: DNS follows now, the proxies within about 5 s"
    if matches; then   # acknowledged: dnsdist's own record is of these files
      [ -z "$failing$stuck" ] || log "automatic Domain list reload works again"
      applied=$post checked=$rkey failing='' stuck=''
    elif [ "$post" = "$now" ]; then   # the files did not change, yet the record differs: dnsdist and this watch disagree
      next_try=$((SECONDS + RETRY))
      if [ -z "$stuck" ]; then
        stuck=1
        log "WARN: dnsdist's record of the loaded Domain list does not match the files although they did not change ($why)." \
            "Retrying every ${RETRY} s. Next: read the [smartdns] lines above, and check dnsdist and free space in /run/sniexit."
      fi
    fi   # else: edited meanwhile; the next rested poll decides
  else
    next_try=$((SECONDS + RETRY)) waited=0
    if [ -z "$failing" ] && [ -n "$up" ]; then
      failing=1
      log "WARN: automatic Domain list reload failed (dnsdist did not accept the request, or could not publish the list)." \
          "The previous list stays active; retrying every ${RETRY} s. Next: read the [smartdns] lines above, check dnsdist and free space in /run/sniexit."
    fi
  fi
done
