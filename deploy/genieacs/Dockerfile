FROM node:22-alpine
ARG GENIEACS_VERSION=1.2.13
RUN npm install -g genieacs@${GENIEACS_VERSION} && npm cache clean --force \
 && adduser -D -u 1001 genieacs && mkdir -p /opt/genieacs/ext && chown -R genieacs /opt/genieacs
USER genieacs
WORKDIR /opt/genieacs
