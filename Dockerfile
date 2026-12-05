ARG GOLANG_VERSION=1.27.4
# Docker only publishes the golang+alpine composite tag at alpine minor granularity
# (no ".../alpine3.24.1"), so the builder stage pins the minor line here...
ARG GOLANG_ALPINE_MINOR=3.24
# ...while the runtime stage below pins the exact patch release. The builder can
# lag the runtime by one minor: there is no golang:1.27.4-alpine3.25 tag yet, and
# both lines ship musl 1.2.6.
ARG ALPINE_VERSION=3.25.0
FROM golang:${GOLANG_VERSION}-alpine${GOLANG_ALPINE_MINOR} AS builder

RUN apk update && apk add --no-cache \
    git make bash build-base linux-headers iproute2

RUN git clone https://github.com/amnezia-vpn/amneziawg-tools.git && cd amneziawg-tools/src && make
RUN git clone https://github.com/drkivi/amneziawg-go.git && cd amneziawg-go && make

FROM alpine:${ALPINE_VERSION}

RUN apk update && apk add --no-cache \
    bash openrc iptables iptables-legacy iproute2 \
    nftables xtables-addons openresolv tcpdump \
    curl iputils knot-utils && \
    apk upgrade --no-cache && \
    rm -rf /var/cache/apk/* /tmp/* /var/tmp/* /var/log/*

COPY --from=builder /go/amneziawg-go/amneziawg-go /usr/bin/amneziawg-go
COPY --from=builder /go/amneziawg-tools/src/wg /usr/bin/awg
COPY --from=builder /go/amneziawg-tools/src/wg-quick/linux.bash /usr/bin/awg-quick
COPY wireguard-fs /

RUN  rm -f /usr/sbin/iptables && \
     rm -f /usr/sbin/ip6tables && \
     ln -sf /usr/sbin/iptables-legacy /usr/sbin/iptables && \
     ln -sf /usr/sbin/iptables-legacy-save /usr/sbin/iptables-save && \
     ln -sf /usr/sbin/iptables-legacy-restore /usr/sbin/iptables-restore && \
     ln -sf /usr/sbin/ip6tables-legacy /usr/sbin/ip6tables && \
     ln -sf /usr/sbin/ip6tables-legacy-save /usr/sbin/ip6tables-save && \
     ln -sf /usr/sbin/ip6tables-legacy-restore /usr/sbin/ip6tables-restore

RUN echo "200 awg" > /etc/iproute2/rt_tables && \
    chmod 644 /etc/iproute2/rt_tables && \
    cat /etc/iproute2/rt_tables

RUN sed -i 's/^\(tty\d\:\:\)/#\1/' /etc/inittab && \
    sed -i \
        -e 's/^#\?rc_env_allow=.*/rc_env_allow="\*"/' \
        -e 's/^#\?rc_sys=.*/rc_sys="docker"/' \
        /etc/rc.conf && \
    [ -f /lib/rc/sh/init.sh ] && sed -i \
        -e 's/VSERVER/DOCKER/' \
        -e 's/checkpath -d "$RC_SVCDIR"/mkdir "$RC_SVCDIR"/' \
        /lib/rc/sh/init.sh || echo "Skipping /lib/rc/sh/init.sh (not found)" && \
    rm -f /etc/init.d/hwdrivers /etc/init.d/machine-id


RUN sed -i 's/cmd sysctl -q \(.*\?\)=\(.*\)/[[ "$(sysctl -n \1)" != "\2" ]] \&\& \0/' /usr/bin/awg-quick

# awg-quick's cmd_up() runs PreUp hooks (resolvconf -u, iptables rules) before
# set_config (which resolves any hostname Endpoint via awg setconf). Running
# resolvconf/iptables first has been observed to break that DNS resolution on
# some devices, causing awg-quick's own EXIT trap to tear the interface back
# down with no visible error. Swap the two calls so set_config runs first.
RUN sed -i '/^\tadd_if$/{N;N;s/\(\tadd_if\)\n\(\texecute_hooks "\${PRE_UP\[@\]}"\)\n\(\tset_config\)/\1\n\3\n\2/}' /usr/bin/awg-quick && \
    awk '/^\tadd_if$/ { getline; if ($0 != "\tset_config") { print "PreUp/set_config reorder patch did not apply as expected" > "/dev/stderr"; exit 1 } }' /usr/bin/awg-quick

RUN rc-update add wg-quick default

VOLUME ["/sys/fs/cgroup"]

HEALTHCHECK --interval=15m --timeout=30s CMD /bin/bash /data/healthcheck.sh

CMD ["/sbin/init"]
