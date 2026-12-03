# Linux runner for bats tests. lint.sh supplies both pins from versions.bash and builds this image for local
# Docker-backed tests and for Linux CI.
ARG TEST_UBUNTU_IMAGE
FROM ${TEST_UBUNTU_IMAGE}
ARG BATS_REF
ARG APT_ARCHIVE=https://snapshot.ubuntu.com/ubuntu/20261202T000000Z
# Bootstrap HTTPS with the exact Ubuntu CA package. APT still verifies the signed snapshot metadata and packages.
ADD --checksum=sha256:6feae1120bdccd6ed2c8895b965f83868e6d9bbe02ea95a37c1546ac86608364 \
  https://snapshot.ubuntu.com/ubuntu/20261202T000000Z/pool/main/c/ca-certificates/ca-certificates_20261130ubuntu0.24.04.1_all.deb \
  /tmp/archive-ca.deb
COPY install-test-packages.sh /tmp/install-test-packages.sh
RUN bash /tmp/install-test-packages.sh "$APT_ARCHIVE" && rm /tmp/install-test-packages.sh
ADD https://github.com/bats-core/bats-core.git#${BATS_REF} /opt/bats/
RUN ln -s /opt/bats/bin/bats /usr/local/bin/bats
ENV LANG=C.UTF-8
USER 65534:65534
WORKDIR /repo
ENTRYPOINT ["bats"]
