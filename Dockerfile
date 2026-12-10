# quorum-k8s-hooks: the image the besu-genesis and besu-node chart hooks run in. The hooks use
# quorum-genesis-tool, kubectl, the AWS CLI, jq and dig (the wait-peer-dns init container), and
# nothing else, so the final image carries only those.
#
# Two stages: everything that is only needed to download and install (curl, unzip, the npm token)
# stays in the build stage. Every download is pinned by version and checked against a SHA-256.
# The base image is pinned by digest; update NODE_IMAGE, KUBECTL_* and AWSCLI_* together.

# node:22-bookworm-slim (index digest, linux/amd64 and others)
ARG NODE_IMAGE=node:22-bookworm-slim@sha256:bb1bfa8eeb0ecbb463fc52f1b689d147b73f53cc57ab6cf0d22eb27504e27070

FROM ${NODE_IMAGE} AS build

ENV DEBIAN_FRONTEND=noninteractive

RUN set -eux; \
    apt-get update; \
    apt-get install -y --no-install-recommends ca-certificates curl unzip; \
    rm -rf /var/lib/apt/lists/*

# kubectl, within one minor version of the clusters (EKS 1.37). The checksum is dl.k8s.io's
# kubectl.sha256 for this version.
ARG KUBECTL_VERSION=v1.37.4
ARG KUBECTL_SHA256=dbb78632a3ce9f64c5dbe98bf4200d3063ef67f806745cdf95caf0e1497f4ca8
RUN set -eux; \
    curl -fsSLo /usr/local/bin/kubectl "https://dl.k8s.io/release/${KUBECTL_VERSION}/bin/linux/amd64/kubectl"; \
    echo "${KUBECTL_SHA256}  /usr/local/bin/kubectl" | sha256sum -c -; \
    chmod a+x /usr/local/bin/kubectl

# AWS CLI v2. AWS publishes a PGP signature, not a checksum: the SHA-256 below is of the zip whose
# .sig verified against the AWS CLI Team key (fingerprint FB5D B77F D5C1 18B8 0511 ADA8 A631 0ACC
# 4672 475C, from the AWS CLI install guide). Re-verify the signature when changing the version.
ARG AWSCLI_VERSION=2.43.6
ARG AWSCLI_SHA256=c435cfde7e21708fb004da4e8cf18b6bb0a2b1da8069f542df5a62627759d794
RUN set -eux; \
    cd /tmp; \
    curl -fsSLo awscliv2.zip "https://awscli.amazonaws.com/awscli-exe-linux-x86_64-${AWSCLI_VERSION}.zip"; \
    echo "${AWSCLI_SHA256}  awscliv2.zip" | sha256sum -c -; \
    unzip -q awscliv2.zip; \
    ./aws/install --install-dir /usr/local/aws-cli --bin-dir /usr/local/bin; \
    rm -rf aws awscliv2.zip

# --- Install the package from GitHub Packages ---
# These are set by the GitHub Actions build step:
#   build-arg SCOPE=@quantnetwork
#   build-arg PACKAGE=@quantnetwork/quorum-genesis-tool
#   build-arg VERSION=<published version>
# The pull request build (image-pr.yml) instead sets PACKAGE_TGZ to the `npm pack` of the PR's code,
# a file in the build context, so it tests the code under review without publishing anything.
ARG SCOPE=@quantnetwork
ARG PACKAGE=@quantnetwork/quorum-genesis-tool
ARG VERSION
ARG PACKAGE_TGZ=

# Pass the GitHub token as a BuildKit secret named "npm_token"
# (workflow does: secrets: "npm_token=${{ secrets.GITHUB_TOKEN }}"). It never reaches the final image.
RUN --mount=type=secret,id=npm_token \
    --mount=type=bind,target=/context \
    set -eux; \
    if [ -n "$PACKAGE_TGZ" ]; then \
      npm i -g "/context/${PACKAGE_TGZ}"; \
    else \
      TOKEN="$(cat /run/secrets/npm_token)"; \
      printf "%s:registry=https://npm.pkg.github.com\n//npm.pkg.github.com/:_authToken=%s\nalways-auth=true\n" "$SCOPE" "$TOKEN" > /tmp/.npmrc; \
      NPM_CONFIG_USERCONFIG=/tmp/.npmrc npm i -g "${PACKAGE}@${VERSION}"; \
      rm -f /tmp/.npmrc; \
    fi

FROM ${NODE_IMAGE}

ENV DEBIAN_FRONTEND=noninteractive

# Optional: match your previous machine-id + kube dir
RUN set -eux; \
    mkdir -p /root/.kube; \
    echo "fd97de6b91a121428112c52e5fe04a15" > /etc/machine-id

# Only what the hooks run: jq, and dig (dnsutils) for the wait-peer-dns init container. The base
# image's npm, corepack and yarn go: the tool runs on node alone, and no hook in the besu-genesis or
# besu-node charts calls them.
RUN set -eux; \
    apt-get update; \
    apt-get install -y --no-install-recommends ca-certificates jq dnsutils; \
    rm -rf /var/lib/apt/lists/*; \
    rm -rf /usr/local/lib/node_modules/npm /usr/local/lib/node_modules/corepack /opt/yarn-v*; \
    rm -f /usr/local/bin/npm /usr/local/bin/npx /usr/local/bin/corepack /usr/local/bin/yarn /usr/local/bin/yarnpkg

COPY --from=build /usr/local/bin/kubectl /usr/local/bin/kubectl
COPY --from=build /usr/local/aws-cli /usr/local/aws-cli
COPY --from=build /usr/local/lib/node_modules/@quantnetwork /usr/local/lib/node_modules/@quantnetwork
RUN set -eux; \
    ln -s /usr/local/aws-cli/v2/current/bin/aws /usr/local/bin/aws; \
    ln -s ../lib/node_modules/@quantnetwork/quorum-genesis-tool/index.js /usr/local/bin/quorum-genesis-tool; \
    kubectl version --client; \
    aws --version; \
    jq --version; \
    dig -v; \
    quorum-genesis-tool --help >/dev/null; \
    for c in npm npx yarn yarnpkg corepack; do \
      if command -v "$c"; then echo "$c is still in the image"; exit 1; fi; \
    done

# If this image is meant to run the CLI directly:
ENTRYPOINT ["quorum-genesis-tool"]
