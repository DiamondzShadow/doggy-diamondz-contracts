# OSS Scanner build for doggy-diamondz-contracts (Foundry). Network is available during this build only.
FROM debian:bookworm
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates curl git build-essential \
    && rm -rf /var/lib/apt/lists/*

# Foundry, pinned to the version the test suite is run with.
ENV FOUNDRY_DIR=/opt/foundry PATH=/opt/foundry/bin:$PATH
RUN curl -sSL https://foundry.paradigm.xyz | bash && /opt/foundry/bin/foundryup --install v1.5.1

COPY . /src
WORKDIR /src

# Libraries are git submodules pinned to exact commits; fetch them if the checkout did not include them.
RUN if [ ! -f lib/forge-std/src/Test.sol ]; then \
      git submodule update --init --recursive || ( \
        rm -rf lib/* && \
        git clone -q https://github.com/foundry-rs/forge-std lib/forge-std && git -C lib/forge-std checkout -q f3dae6e6ee381f25eb6a246f7da9b85c91a68219 && \
        git clone -q https://github.com/OpenZeppelin/openzeppelin-contracts lib/openzeppelin-contracts && git -C lib/openzeppelin-contracts checkout -q 5fd1781b1454fd1ef8e722282f86f9293cacf256 && \
        git clone -q --recurse-submodules https://github.com/Uniswap/v4-periphery lib/v4-periphery && git -C lib/v4-periphery checkout -q c6e4754dab11bd38c6f08ac51c3c868569e93d64 && git -C lib/v4-periphery submodule update --init --recursive && \
        git clone -q https://github.com/hyperliquid-dev/hyper-evm-lib.git lib/hyper-evm-lib && git -C lib/hyper-evm-lib checkout -q b9f8a45f33e5db18683299685b16f019ff339c26 ) ; \
    fi

# Compile (downloads solc while the network is still up), then run the offline test suite once.
RUN forge build && FOUNDRY_PROFILE=hyper forge build || true
RUN forge test --offline --no-match-path "test/*.fork.t.sol" || echo "WARNING: forge test reported failures"
