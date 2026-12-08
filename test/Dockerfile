FROM debian:trixie-slim
RUN apt-get update -qq && apt-get install -y -qq --no-install-recommends openssh-server openssh-client git jq >/dev/null \
 && rm -rf /var/lib/apt/lists/* && mkdir -p /run/sshd && useradd -m -u 1000 agent \
 && useradd -m -s /usr/bin/git-shell git && install -d -o agent /env /agent /ws
USER agent
WORKDIR /home/agent
