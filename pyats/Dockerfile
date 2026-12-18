# The upstream pyATS MCP image (built from automateyournetwork/pyATS_MCP, see the
# pyats-mcp-base service in docker-compose.yml) plus the client programs pyATS
# shells out to. The upstream image ships only openssh-client, so a testbed with
# `protocol: telnet` fails with "'telnet' command not available".
FROM base
RUN apt-get update \
 && apt-get install -y --no-install-recommends telnet \
 && rm -rf /var/lib/apt/lists/*
