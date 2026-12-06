# shellcheck shell=bash
# Test toolchain shared by the unit-test image, integration fixtures and Windows CI.
export TEST_UBUNTU_IMAGE=ubuntu:24.04@sha256:562111b88caa79c71391c0c4d3c2114a7d5c35915c20561fd893cb1e07929e6b
export BATS_REF=eb7f42f8d608ac693d7a4b67474f6714ea68cfc5 # v1.14.0
# Node of extension/.nvmrc (type stripping, so fixtures run the extension's TypeScript without a build)
export TEST_NODE_IMAGE=node:22.18.0-bookworm@sha256:3266bc9e8bee1acc8a77386eefaf574987d2729b8c5ec35b0dbd6ddbc40b0ce2
# The environment image of positron-remote's project template (project-template/container.json @ 9ff6fca) and its
# published Positron build, the image Open starts for it. Integration fixtures run them; ci.yml checks the Positron
# build's provenance as hosts do (.github/scripts/provenance-pin.sh).
export TEMPLATE_ENV_IMAGE=ghcr.io/fnkc-stats/r-env@sha256:13f9a16cc0fdae21e96a08d3fb7b1e937360de80991c0318ac7dda512514e24d
export TEMPLATE_POSITRON_IMAGE=ghcr.io/fnkc-stats/r-env@sha256:9c100ee5a4d6d6641e6e370a6e8510a70c95b72764dce2575496d2fe0a2f72c2
