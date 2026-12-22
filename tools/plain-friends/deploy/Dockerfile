# plain-team on Railway (docs/messages-prod-deploy.md, "Plain Team").
# Root directory /tools/plain-friends; config file
# /tools/plain-friends/deploy/railway.json. One replica, a volume at /data.

FROM golang:1.27-bookworm AS build
# plainteam selects plain-team's main; the AI layer (tools/plain-friends/assist)
# is always linked; production needs its key (the bot refuses to start without it), and the AI gate keeps it from calling out until the eval records pass.
ARG TAGS=plainteam
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY . .
RUN CGO_ENABLED=0 go build -trimpath -tags "$TAGS" -o /out/plain-team .

# Litestream 0.3: the last line with age encryption (0.5 refuses an age
# block; docs/decisions.md, "Plain Team: Litestream").
FROM litestream/litestream:0.3.13 AS litestream

FROM debian:bookworm-slim
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates && rm -rf /var/lib/apt/lists/*
COPY --from=build /out/plain-team /usr/local/bin/plain-team
COPY --from=litestream /usr/local/bin/litestream /usr/local/bin/litestream
COPY deploy/litestream.yml /etc/litestream.yml
COPY deploy/start.sh /usr/local/bin/plain-team-start
# The help bundles (scripts/help-build.sh): help-<build>.json for each TestFlight build, and
# help-dev.json, which only the dev server (PLAIN_TEAM_ENV=dev) answers Plain Dev builds from.
COPY help /usr/local/share/plain-team/help
# The production AI gate (team_aigate.go): the bar and the eval records written on dev. The
# records may be missing (the wildcard copies what exists); then production's AI stays off (a
# missing last-notes.json only leaves every release note out of the answers, a missing last-known.json
# every known problem title).
COPY eval/gates.json eval/last-smoke.jso[n] eval/last-retrieval.jso[n] eval/last-notes.jso[n] eval/last-known.jso[n] /usr/local/share/plain-team/eval/
ENV PLAIN_TEAM_DB=/data/plain-team.db
ENV PLAIN_TEAM_HELP_DIR=/usr/local/share/plain-team/help
ENV PLAIN_TEAM_EVAL_DIR=/usr/local/share/plain-team/eval
CMD ["/usr/local/bin/plain-team-start"]
