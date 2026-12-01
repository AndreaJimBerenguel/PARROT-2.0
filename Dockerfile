# Use the official Ubuntu base image
FROM ubuntu:latest

# Set environment variables to avoid user interaction during installation
ENV DEBIAN_FRONTEND=noninteractive

# Add build arguments for local paths
ARG ANDROID_SDK_LOCAL_PATH=./commandlinetools-linux-13114758_latest.zip
ARG MITMPROXY_LOCAL_PATH=./mitmproxy-12.1.2-linux-x86_64.tar.gz
ARG ENABLE_MITM=no
ARG AVD_API_LEVEL=35
ENV ENABLE_MITM=${ENABLE_MITM}
ENV AVD_API_LEVEL=${AVD_API_LEVEL}

RUN echo "MITMPROXY_LOCAL_PATH value: ${MITMPROXY_LOCAL_PATH}"
RUN echo "ANDROID_SDK_LOCAL_PATH value: ${ANDROID_SDK_LOCAL_PATH}"

# Update the system and install dependencies
RUN apt-get update && apt-get install -y \
    wget \
    tar \
    tcpdump \
    curl \
    unzip \
    python3 \
    python3-pip \
    iputils-ping \
    openjdk-17-jdk \
    dnsutils \
    iproute2 \
    iptables \
    libpulse0 \
    x11-apps \
    libice6 \
    libgl1 \
    libglu1-mesa \
    libxext6 \
    libxrender1 \
    libxtst6 \
    libxi6 \
    libfreetype6 \
    libfontconfig1 \
    xvfb \
    mesa-utils && \
    rm -rf /var/lib/apt/lists/*

# Download the mitmproxy binary
COPY ${MITMPROXY_LOCAL_PATH} /tmp/mitmproxy.tar.gz

# Extract the binary
RUN tar -xzf /tmp/mitmproxy.tar.gz -C /tmp/ && \
    ls -l /tmp/ && \
    mv /tmp/mitmproxy /usr/local/bin/ && \
    mv /tmp/mitmdump /usr/local/bin/ && \
    mv /tmp/mitmweb /usr/local/bin/ && \
    rm -rf /tmp/mitmproxy.tar.gz

RUN mkdir -p /opt/android-sdk/cmdline-tools

# Copy the Android SDK from the local path
COPY ${ANDROID_SDK_LOCAL_PATH} /opt/android-sdk/cmdline-tools/commandlinetools-linux.zip

# Extract the Android SDK
RUN cd /opt/android-sdk/cmdline-tools && \
    unzip commandlinetools-linux.zip && \
    mv cmdline-tools/ latest/ && \
    rm commandlinetools-linux.zip

WORKDIR /opt/android-sdk/cmdline-tools/latest/bin 

RUN yes | ./sdkmanager --update && \
    yes | ./sdkmanager "emulator" "platform-tools" "platforms;android-${AVD_API_LEVEL}" "system-images;android-${AVD_API_LEVEL};google_apis;x86_64"

RUN ./avdmanager create avd \
    -n avd-android-${AVD_API_LEVEL}-withoutplaystore \
    -k "system-images;android-${AVD_API_LEVEL};google_apis;x86_64" \
    --device "pixel_7" \
    --force

# Bigger /data partition for heavy apps and games (the image file grows on demand,
# but the emulator refuses to start unless the host has size x 1.2 free)
ARG AVD_DATA_PARTITION_SIZE=8G
RUN CONFIG=/root/.android/avd/avd-android-${AVD_API_LEVEL}-withoutplaystore.avd/config.ini && \
    sed -i '/^disk.dataPartition.size/d' "$CONFIG" && \
    echo "disk.dataPartition.size=${AVD_DATA_PARTITION_SIZE}" >> "$CONFIG" && \
    grep dataPartition "$CONFIG"

WORKDIR /opt/android-sdk/emulator

# Copy start-up script
COPY start.sh /start.sh
RUN chmod +x /start.sh

# Expose ports (default ports: 8080 for HTTP, 8081 for web interface)
EXPOSE 8080 8081 5554 5555

# Add these configurations for better emulator performance and state saving
ENV EMULATOR_MEMORY=4096
ENV EMULATOR_CORES=4
ENV EMULATOR_NO_SNAPSHOT_LOAD=0
ENV EMULATOR_NO_SNAPSHOT_SAVE=0
ENV QT_X11_NO_MITSHM=1
ENV ANDROID_EMULATOR_WAIT_TIME_BEFORE_KILL=60

# Run the start-up script
ENTRYPOINT ["/bin/bash"]
CMD ["/start.sh"]