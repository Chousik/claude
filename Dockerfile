FROM node:22-bookworm-slim

RUN apt-get update && apt-get install -y \
    git \
    openssh-client \
    curl \
    python3 \
    python3-pip \
    ca-certificates \
    privoxy \
    tzdata \
    locales \
    && localedef -i en_US -f UTF-8 en_US.UTF-8 \
    && rm -rf /var/lib/apt/lists/*

RUN npm install -g @anthropic-ai/claude-code

COPY privoxy.conf /etc/privoxy/config

RUN mkdir -p /workspace /home/node/.claude \
    && chown -R node:node /workspace /home/node

USER node

WORKDIR /workspace

CMD ["sh", "-c", "privoxy --no-daemon /etc/privoxy/config & sleep 1; exec claude"]