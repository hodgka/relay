# Layer test image for odin-registry.
#
# Layer structure is intentional:
#
#   Layer 1 – base OS (pulled from Hub, large, never changes between test builds)
#   Layer 2 – package install (slow to build, stable once built)
#   Layer 3 – config file   ← only this layer changes between the two test builds
#
# On the second push you should see layers 1 and 2 skipped by Docker (already
# on the device) and only layer 3 transferred.

FROM alpine:3.19

# Layer 2: stable package layer — cache-hit on every rebuild as long as this
# line doesn't change.
RUN apk add --no-cache bash curl && \
    echo "packages installed at build time" > /app-info.txt

# Layer 3: thin config layer — COPY invalidates this layer whenever config.txt
# is modified, giving us a new digest that must be transferred.
COPY config.txt /config.txt

CMD ["sh", "-c", "echo '=== config ===' && cat /config.txt && echo '=== info ===' && cat /app-info.txt"]
