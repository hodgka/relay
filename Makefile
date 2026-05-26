BINARY      := relay
DEVICE_USER ?= pi
DEVICE_IP   ?= 192.168.1.25
DEVICE_PATH ?= ~/relay

.PHONY: build build-debug test deploy run-server clean

## Build the binary for the local machine (macOS)
build:
	odin build . -out:$(BINARY)

## Build with debug info and tracking allocator (reports leaks on exit)
build-debug:
	odin build . -out:$(BINARY) -debug

## Run all tests (unit + integration)
## Integration tests require the binary to be built first: make build && make test
test:
	odin test tests/

## Sync source to the device and build there via SSH.
## Requires Odin installed on the device (Raspberry Pi / Jetson).
deploy:
	ssh $(DEVICE_USER)@$(DEVICE_IP) "mkdir -p $(DEVICE_PATH)"
	rsync -az --delete \
	  registry main.odin vendor Makefile \
	  $(DEVICE_USER)@$(DEVICE_IP):$(DEVICE_PATH)/
	ssh $(DEVICE_USER)@$(DEVICE_IP) \
	  "bash -lc 'cd $(DEVICE_PATH) && odin build . -out:relay'"
	@echo "Binary ready at $(DEVICE_USER)@$(DEVICE_IP):$(DEVICE_PATH)/relay"

## Start the server locally (for testing)
run-server: build
	./$(BINARY) serve

clean:
	rm -f $(BINARY)
