# Select one of the pinned multi-platform indexes below, never a build image.
ARG DISTRO=debian12
FROM debian:bookworm-slim@sha256:e67eeead736ff7bbe258ef088bff683635c561b1fcfefad0806c1df4ab49ce0e AS debian12
FROM ubuntu:22.04@sha256:b000e69a50ff940390233025e7a337fb8469b509e2334fa4d018ac30f3e18cdb AS ubuntu2204
FROM ubuntu:24.04@sha256:168a88cc61bdd95c8f871e3903d4e0a525e340c2b28a70dadd6d1503ecc7c391 AS ubuntu2404

FROM ${DISTRO} AS runtime
RUN apt-get update && apt-get install -y --no-install-recommends \
    perl procps libstdc++6 libtinfo6 libgcc-s1 libc6 \
    && rm -rf /var/lib/apt/lists/* && useradd -m tester
USER tester
WORKDIR /home/tester
RUN ps -o lstart= -p $$ && perl -T -MSocket -e 'require "syscall.ph"; &SYS_pidfd_open(); &SYS_pidfd_send_signal()'

# The hub also looks in /bin and /usr/bin, so changing PATH isn't enough.
FROM runtime AS no-perl
USER root
RUN rm -f /bin/perl /usr/bin/perl
USER tester

FROM runtime AS no-ps
USER root
RUN rm -f /bin/ps /usr/bin/ps
USER tester

FROM runtime AS no-tinfo
USER root
RUN rm /usr/lib/$(uname -m)-linux-gnu/libtinfo.so.6
USER tester

FROM runtime AS no-cxx
USER root
RUN rm /usr/lib/$(uname -m)-linux-gnu/libstdc++.so.6
USER tester

# Check the unit offline. Only the user-manager calls go to a recording stand-in.
FROM runtime AS unit
USER root
RUN apt-get update && apt-get install -y --no-install-recommends systemd && \
    mv /bin/systemctl /bin/systemctl.real && ln -s /home/tester/systemctl /bin/systemctl
USER tester

# Pre-SCTP-fix archives need this for their own status and pid commands.
FROM runtime AS upgrade
USER root
RUN apt-get update && apt-get install -y --no-install-recommends libsctp1
USER tester
