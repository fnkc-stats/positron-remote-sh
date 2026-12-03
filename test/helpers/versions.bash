# shellcheck shell=bash
# Test toolchain shared by the unit-test image, integration fixtures and Windows CI.
export TEST_UBUNTU_IMAGE=ubuntu:24.04@sha256:562111b88caa79c71391c0c4d3c2114a7d5c35915c20561fd893cb1e07929e6b
export BATS_REF=eb7f42f8d608ac693d7a4b67474f6714ea68cfc5 # v1.14.0
