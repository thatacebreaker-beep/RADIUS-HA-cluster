FROM freeradius/freeradius-server:latest

USER root

RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        freeradius-redis \
    && apt-get clean \
    && rm -rf /var/lib/apt/lists/* /tmp/* /var/tmp/*

USER freerad
