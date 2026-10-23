# Scratch image for the herdr spike: the default Shotgun image plus Codex CLI.
# Not shipped. Used through the `containerfile` override key of a throwaway repo.
FROM localhost/shotgun-agent:latest
USER root
RUN npm install -g @openai/codex && npm cache clean --force
USER dev
WORKDIR /workspace
ENTRYPOINT ["/usr/local/bin/shotgun-entrypoint"]
CMD ["codex"]
