# plain-team on Railway (docs/messages-prod-deploy.md, "Plain Team").
# Root directory /tools/plain-friends; config file
# /tools/plain-friends/deploy/railway.json. One replica, a volume at /data.

FROM golang:1.27-bookworm AS build
# plainteam selects plain-team's main; the AI layer (tools/plain-friends/assist)
# is always linked, and PLAIN_TEAM_AI=off or no key keeps it from calling out.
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
ENV PLAIN_TEAM_DB=/data/plain-team.db
CMD ["/usr/local/bin/plain-team-start"]
