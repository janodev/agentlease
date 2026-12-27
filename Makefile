.PHONY: build test

SWIFT_JOBS ?= 2

# With an installed AgentLease, builds and tests take turns with the other ones on this Mac. The
# tests start AgentLease themselves, which it refuses inside a lease, so they must not know of it.
ifneq ($(shell command -v agentlease),)
COMPILE = agentlease run --kind compile --label 'Compile agentlease' --
TEST = agentlease run --kind parallel-test --label 'Test agentlease' -- env -u AGENTLEASE_BEAD_ID \
	-u AGENTLEASE_HELD_RESOURCES -u AGENTLEASE_OUTER_RESOURCES -u AGENTLEASE_HOME \
	-u AGENTLEASE_LEASE_DESCRIPTORS -u AGENTLEASE_RUN_ID -u AGENTLEASE_PRIORITY
endif

build:
	$(COMPILE) swift build --jobs $(SWIFT_JOBS)

# Other suites spawning processes can transiently retain file descriptions
# during tests that assert immediate release. Each suite drives its own concurrency.
test:
	$(COMPILE) swift build --build-tests --jobs $(SWIFT_JOBS)
	$(TEST) swift test --skip-build --no-parallel --jobs $(SWIFT_JOBS)
