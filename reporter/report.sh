#!/usr/bin/env bash
# Reporter for the moog Antithesis dashboard (oracle and agent hosts).
#
# Lists containers through the Docker Engine API on the unix socket,
# keeps those whose name matches `moog`, and PATCHes the body of one
# status issue through the GitHub API. Only bash, curl and jq drive it
# (plus head and GNU awk for the log stream); no docker CLI, no shell
# access beyond the socket, raw logs never leave the host, only
# name/image/status and two integers.
#
# Configuration (environment):
#   REPORTER_ROLE        oracle or agent
#   DOCKER_SOCKET        default /var/run/docker.sock
#   REPORT_REPOSITORY    default lambdasistemi/moog-antithesis-dashboard
#   STATUS_ISSUE_NUMBER  issue number to PATCH (not needed in dry-run)
#   STATUS_TOKEN_FILE    default /run/secrets/status-token
#   REPORT_DRY_RUN=1     print the payload and exit 0, no token, no issue
#                        number and no outward request
#   REPORT_STATE_FILE    comparison state (default /tmp/report-state.json)
#   REPORT_HEARTBEAT_SECONDS default 300; unchanged reports refresh then
#   REPORT_API_BASE      default https://api.github.com (test seam for the
#                        smoke; production uses the default and nothing else)
#
# Agent role: same container list as oracle plus `errors_6h` (log lines
# matching `exception|error`, case-insensitive, over the last 6 hours) and
# `published_24h` (lines matching `Published result` over the last 24 hours)
# of the first container whose name matches `moog-agent`, read through
# `GET /containers/<id>/logs`. The log stream is multiplexed (8-byte
# frames); it is demultiplexed in memory and pipes only, counted line by
# line, and never written to disk, printed, or included in any output,
# error or payload. If no moog-agent container exists or the logs call
# fails, the reporter exits non-zero and the previous issue body stays.
#
# The token travels via curl's stdin config, never argv. Failures leave
# the previous issue body and exit non-zero with a message that never
# contains the token.
set -euo pipefail

ROLE=${REPORTER_ROLE:-oracle}
DOCKER_SOCKET=${DOCKER_SOCKET:-/var/run/docker.sock}
REPORT_REPOSITORY=${REPORT_REPOSITORY:-lambdasistemi/moog-antithesis-dashboard}
STATUS_TOKEN_FILE=${STATUS_TOKEN_FILE:-/run/secrets/status-token}
REPORT_API_BASE=${REPORT_API_BASE:-https://api.github.com}
REPORT_STATE_FILE=${REPORT_STATE_FILE:-/tmp/report-state.json}
REPORT_HEARTBEAT_SECONDS=${REPORT_HEARTBEAT_SECONDS:-300}
[[ $REPORT_HEARTBEAT_SECONDS =~ ^[1-9][0-9]*$ ]] || {
    echo "reporter: invalid heartbeat interval" >&2
    exit 1
}

if [[ $ROLE == "mpfs" ]]; then
    payload=$(bash "$(dirname "${BASH_SOURCE[0]}")/mpfs.sh") || exit 1
else
    agent_mode=0
    if [[ $ROLE == "agent" ]]; then
        agent_mode=1
    elif [[ $ROLE != "oracle" ]]; then
        echo "reporter: unsupported REPORTER_ROLE: $ROLE (want oracle or agent)" >&2
        exit 1
    fi

    [[ -S $DOCKER_SOCKET || -e $DOCKER_SOCKET ]] || {
        echo "reporter: no Docker socket in $DOCKER_SOCKET" >&2
        exit 1
    }

    # Bound input to 2 MiB plus one overflow byte. GNU awk reads the
    # binary window as one record (RS matches only an empty input).
    # Emit payload chunks without separators so even split lines count
    # correctly. Only the final count reaches Bash. pipefail propagates
    # fetch and framing failures, including a truncated last frame.
    count_logs() {
        local id=$1 since=$2 metric=$3
        curl -sS --fail --max-time 30 --unix-socket "$DOCKER_SOCKET" \
            "http://localhost/containers/$id/logs?stdout=1&stderr=1&since=$since" |
            head -c 2097153 |
            LC_ALL=C gawk -v RS='^$' '
                BEGIN {
                    for (i = 0; i < 256; i++) byte[sprintf("%c", i)] = i
                }
                {
                    n = length($0)
                    if (n > 2097152) exit 1
                    for (pos = 1; pos <= n; pos += size) {
                        if (pos + 7 > n || substr($0, pos, 4) !~ /^[\001\002]\000\000\000$/) exit 1
                        size = 0
                        for (i = 4; i < 8; i++)
                            size = size * 256 + byte[substr($0, pos + i, 1)]
                        pos += 8
                        if (size > n - pos + 1) exit 1
                        printf "%s", substr($0, pos, size)
                    }
                }
            ' |
            LC_ALL=C gawk -v metric="$metric" '
                metric == "errors" && tolower($0) ~ /error|exception/ { count++ }
                metric == "published" && /Published result/ { count++ }
                END { print count + 0 }
            '
    }

    reported_at=$(date -u +%FT%TZ)

    # Docker Engine API on the unix socket: GET /containers/json.
    # Names look like ["/oracle-moog-oracle-1"]; Image like
    # "ghcr.io/org/moog-oracle:main" or "moog-oracle:v0.5.1.5"; Status like
    # "Up 5 days". Keep those whose name matches `moog`, drop the registry
    # prefix from the image, keep the API Status string verbatim.
    docker_json=$(curl -sS --fail --max-time 15 --unix-socket "$DOCKER_SOCKET" http://localhost/containers/json) || {
        echo "reporter: failed to list containers from $DOCKER_SOCKET" >&2
        exit 1
    }

    payload=$(jq -c --arg reported_at "$reported_at" '
    def strip_registry:
        if test("/") and ((split("/")[0] | test("[.:]"))) then
            (split("/")[1:] | join("/"))
        else
            .
        end;
    [ (. // [])[]
      | select((.Names // []) | map(test("moog")) | any)
      | {
          name: ((.Names[0] // "") | ltrimstr("/")),
          image: ((.Image // "") | strip_registry),
          status: (.Status // "")
        }
      | select(.name != "" and (.name | length <= 200)
               and (.image | length <= 200) and (.status | length <= 200))
    ] | sort_by(.name)
' <<<"$docker_json") || {
        echo "reporter: failed to build payload from Docker API output" >&2
        exit 1
    }

    if ((agent_mode)); then
        agent_id=$(jq -r '[.[] | select((((.Names[0] // "") | ltrimstr("/")) | test("moog-agent")))] | .[0].Id // empty' <<<"$docker_json") || {
            echo "reporter: failed to read containers from Docker API output" >&2
            exit 1
        }
        [[ -n $agent_id ]] || {
            echo "reporter: no moog-agent container" >&2
            exit 1
        }
        now_epoch=$(date +%s)
        errors_6h=$(count_logs "$agent_id" "$((now_epoch - 21600))" errors) || {
            echo "reporter: failed to fetch agent logs" >&2
            exit 1
        }
        published_24h=$(count_logs "$agent_id" "$((now_epoch - 86400))" published) || {
            echo "reporter: failed to fetch agent logs" >&2
            exit 1
        }
        payload=$(jq -n -c --arg role "$ROLE" --arg reported_at "$reported_at" \
            --argjson errors_6h "$errors_6h" --argjson published_24h "$published_24h" \
            --argjson containers "$payload" \
            '{role: $role, containers: $containers, errors_6h: $errors_6h, published_24h: $published_24h, reported_at: $reported_at}') || {
            echo "reporter: failed to build payload from Docker API output" >&2
            exit 1
        }
    else
        payload=$(jq -n -c --arg role "$ROLE" --arg reported_at "$reported_at" \
            --argjson containers "$payload" \
            '{role: $role, containers: $containers, reported_at: $reported_at}') || {
            echo "reporter: failed to build payload from Docker API output" >&2
            exit 1
        }
    fi

fi

if [[ $ROLE == "mpfs" && -s $STATUS_TOKEN_FILE ]] && [[ $payload == *"$(cat "$STATUS_TOKEN_FILE")"* ]]; then
    echo 'reporter: mounted credential found in MPFS observation' >&2
    exit 1
fi

if [[ ${REPORT_DRY_RUN:-0} == "1" ]]; then
    printf '%s\n' "$payload"
    exit 0
fi

[[ -n ${STATUS_ISSUE_NUMBER:-} ]] || {
    echo "reporter: no STATUS_ISSUE_NUMBER" >&2
    exit 1
}
[[ -r $STATUS_TOKEN_FILE ]] || {
    echo "reporter: no token file in $STATUS_TOKEN_FILE" >&2
    exit 1
}

# Compare stable facts, excluding timestamps and elapsed uptime text.
comparison=$(jq -cS '
    def stable_status:
        if startswith("Up ") then
            "Up" + (try capture("(?<health>\\([^)]*\\))$").health catch "")
        elif test("^(Exited|Restarting) \\([0-9]+\\)") then
            capture("^(?<state>(Exited|Restarting) \\([0-9]+\\))").state
        else . end;
    del(.reported_at) | if has("containers") then .containers |= map(.status |= stable_status) else . end
' <<<"$payload")
now_epoch=$(date +%s)
if [[ -r $REPORT_STATE_FILE ]] && jq -e \
    --argjson comparison "$comparison" --argjson now "$now_epoch" \
    --argjson heartbeat "$REPORT_HEARTBEAT_SECONDS" '
    .comparison == $comparison and (.reported_epoch | type) == "number"
    and .reported_epoch <= $now and ($now - .reported_epoch) < $heartbeat
' "$REPORT_STATE_FILE" >/dev/null 2>&1; then
    exit 0
fi

api_url="$REPORT_API_BASE/repos/$REPORT_REPOSITORY/issues/$STATUS_ISSUE_NUMBER"
patch_json=$(jq -n -c --arg body "$payload" '{body: $body}')

# Token via curl's stdin config, never argv. The patch body holds only the
# public payload, never the token. Any failure message below is generic on
# purpose: it must never contain the token.
if ! printf 'header = "Authorization: Bearer %s"\nheader = "Accept: application/vnd.github+json"\n' \
    "$(cat "$STATUS_TOKEN_FILE")" |
    curl -K - -sS --fail --max-time 30 -X PATCH \
        -H "Content-Type: application/json" \
        --data "$patch_json" "$api_url" >/dev/null; then
    echo "reporter: failed to update status issue $STATUS_ISSUE_NUMBER in $REPORT_REPOSITORY" >&2
    exit 1
fi

# Retain only successfully published public facts. A failed PATCH must retry.
umask 077
state_tmp=$(mktemp "$(dirname "$REPORT_STATE_FILE")/.report-state.XXXXXX")
trap 'rm -f "$state_tmp"' EXIT
jq -n --argjson comparison "$comparison" --argjson reported_epoch "$now_epoch" \
    '{comparison: $comparison, reported_epoch: $reported_epoch}' >"$state_tmp"
mv "$state_tmp" "$REPORT_STATE_FILE"
