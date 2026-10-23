# Scratch image for the herdr spike: the default Shotgun image plus Claude Code.
# Not shipped. Used through the `containerfile` override key of a throwaway repo.
FROM localhost/shotgun-agent:latest
USER root
RUN npm install -g @anthropic-ai/claude-code && npm cache clean --force
USER dev
WORKDIR /workspace
ENTRYPOINT ["/usr/local/bin/shotgun-entrypoint"]
CMD ["claude"]
