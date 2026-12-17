# The backups' image (deploy/backup/raqam-backup, raqam-drill and raqam-restore-media), built with the back end's images
# and with the same tag (deploy/build.sh <environment> backend), from the repository's root:
#
#   docker build -f deploy/backup.Dockerfile .
#
# PostgreSQL 16's own client programs (the server's major version), age to encrypt and to open, rclone to reach R2.
# Nothing secret is in it: the keys come from the environment's files when it runs (deploy/compose.yaml, service
# backup).

ARG POSTGRES_IMAGE=postgres:16-trixie
ARG RCLONE_IMAGE=rclone/rclone:1.75.1

FROM ${RCLONE_IMAGE} AS rclone

FROM ${POSTGRES_IMAGE} AS backup
# The distribution's security fixes, also those published after the base image: OS_UPDATES is the build's day
# (deploy/build.sh), so the first build of a day installs them again instead of reusing an older layer.
ARG OS_UPDATES
RUN apt-get update \
    && apt-get upgrade -y --no-install-recommends \
    && apt-get install -y --no-install-recommends age ca-certificates \
    && rm -rf /var/lib/apt/lists/* \
    && age --version
COPY --from=rclone /usr/local/bin/rclone /usr/local/bin/rclone
COPY deploy/backup/raqam-backup deploy/backup/raqam-drill deploy/backup/raqam-restore-media /usr/local/bin/
COPY backend/scripts/check-restore.sh backend/scripts/restore-probes.sql database/tests/normalizer_cases.json /opt/raqam/
RUN chmod 0755 /usr/local/bin/raqam-backup /usr/local/bin/raqam-drill /usr/local/bin/raqam-restore-media /opt/raqam/check-restore.sh \
    && : > /etc/rclone.conf && chmod 0644 /etc/rclone.conf \
    && rclone version | head -n 1 && pg_dump --version
# rclone's remotes come from the environment (RCLONE_CONFIG_*), never from a file: an empty one, so it does not look.
ENV RCLONE_CONFIG=/etc/rclone.conf
# www-data: the owner of the media files on the storage volume (private ones are mode 600), read only here.
ENV HOME=/tmp
USER 33:33
ENTRYPOINT []
CMD ["raqam-backup"]
