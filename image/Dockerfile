FROM ubuntu:22.04

RUN apt-get update \
 && apt-get install -y openssh-server ca-certificates netcat-openbsd iputils-ping dnsutils \
 && rm -rf /var/lib/apt/lists/*

# Note: customer originally had /usr/sbin/nologin here, which silently breaks SSH login.
# We use /bin/bash and lock down via authorized_keys 'restrict' option instead.
RUN useradd -m -s /bin/bash tunneluser \
 && usermod -p '*' tunneluser \
 && mkdir -p /run/sshd \
 && mkdir -p /home/tunneluser/.ssh \
 && chown -R tunneluser:tunneluser /home/tunneluser/.ssh \
 && chmod 700 /home/tunneluser/.ssh

COPY sshd_config /etc/ssh/sshd_config
COPY entrypoint.sh /entrypoint.sh

# Defuses the customer's 'exec format error':
#   - strips UTF-8 BOM (Windows editors)
#   - strips CRLF (Windows line endings)
# Comment out these two sed calls + convert entrypoint.sh to CRLF locally to REPRODUCE the bug.
RUN sed -i '1s/^\xEF\xBB\xBF//' /entrypoint.sh \
 && sed -i 's/\r$//' /entrypoint.sh \
 && chmod +x /entrypoint.sh

EXPOSE 22
CMD ["/entrypoint.sh"]
