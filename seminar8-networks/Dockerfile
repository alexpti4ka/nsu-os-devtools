FROM alpine:3.22
RUN apk add --no-cache bind-tools busybox-extras curl dnsmasq iproute2 tcpdump tshark
RUN mkdir -p /srv/www && echo 'Network lab is online' > /srv/www/index.html
