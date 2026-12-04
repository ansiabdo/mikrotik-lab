ARG ROUTEROS_IMAGE_TAG=7
FROM evilfreelancer/docker-routeros:${ROUTEROS_IMAGE_TAG}

COPY entrypoint-10eth.sh /usr/local/bin/entrypoint-10eth.sh
RUN sed -i 's/\r$//' /usr/local/bin/entrypoint-10eth.sh && chmod +x /usr/local/bin/entrypoint-10eth.sh

ENTRYPOINT ["/usr/local/bin/entrypoint-10eth.sh"]
