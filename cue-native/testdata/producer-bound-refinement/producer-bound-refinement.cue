@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0

// Private executable fixture lane. Only case-specific, independently frozen
// authority below may assign producer-proven physical occurrences.
package registry

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/yaml"
)

let carrierURL = "https://consumer.example.com/schemas/1.0.0"
let leafURL = "https://server.example.com/schemas/1.0.0"

#ProducerFixtureRawPair: {
	manifest!: string
	wire!:     string
}
#ProducerFixtureRaw: {
	root_manifest!:   string
	root_definition!: string
	packages!: {
		(carrierURL)!: #ProducerFixtureRawPair
		(leafURL)!:    #ProducerFixtureRawPair
	}
}
producerFixtureRaw: #ProducerFixtureRaw

// These are review-time byte pins, NOT adapter-observed receipts or caller
// input. Deployment needs an independently authenticated pin source.
let exactRoot = {
	manifest:   "89a6713f9de1a802f0d1050a876c6936711fc90575a59505871eac8017cbf98f"
	definition: "96bc3220c26137a86e2ecfa10378fe788ab823cb2208d207bbe4668cd2849b00"
}
let exactPairs = {
	(carrierURL): {
		manifest: "f6ff54503e448e293f5862ca0eef0298b563e05ac5664bfb1822d52d8fd25606"
		wire:     "b68503b61bcab3c94618a1ead76e862c8b7035068d4480d0337c260cc0e0550a"
	}
	(leafURL): {
		manifest: "01b8406d5b47440bb26cc346e7e13e7951fbab7a1df5cedaad3386f5020e40fc"
		wire:     "3867a9ee25bd864f3d2846ea2536af5ec48d8a829d88ceb0c8cf071bef78ed4f"
	}
}

#ProducerExactYAMLFixture: {
	raw:      string
	expected: string & =~"^[0-9a-f]{64}$"
	identity: string & !=""
	let inputBytes = raw
	let pin = expected
	let subject = identity
	let observed = hex.Encode(sha256.Sum256(inputBytes))
	verified: {
		if observed != pin {error("producer fixture SHA-256 disagrees with trusted pin: \(subject)")}
		sha256: observed & pin
		if observed == pin {document: yaml.Unmarshal(inputBytes)}
	}
}

let checkedRootManifest = (#ProducerExactYAMLFixture & {
	raw: producerFixtureRaw.root_manifest, expected: exactRoot.manifest, identity: "root manifest"
}).verified
let checkedRootDefinition = (#ProducerExactYAMLFixture & {
	raw: producerFixtureRaw.root_definition, expected: exactRoot.definition, identity: "root definition"
}).verified
let checkedPackages = {
	for url, pins in exactPairs {
		let pair = producerFixtureRaw.packages[url]
		(url): {
			manifest: (#ProducerExactYAMLFixture & {
				raw: pair.manifest, expected: pins.manifest, identity: "\(url) manifest"
			}).verified
			wire: (#ProducerExactYAMLFixture & {
				raw: pair.wire, expected: pins.wire, identity: "\(url) wire"
			}).verified
		}
	}
}

deepMetricRoot:      checkedRootManifest.document
deepMetricAuthoring: checkedRootDefinition.document
stagedDependencyWire: {for url, pair in checkedPackages {(url): pair.wire.document}}

stagedDependencyGraphInput: {
	root_schema_url: checkedRootManifest.document.schema_url
	direct: [for row in checkedRootManifest.document.dependencies {row.schema_url}]
	packages: {
		for url, pair in checkedPackages {
			let manifestDoc = pair.manifest.document
			let wireDoc = pair.wire.document
			(url): {
				manifest: {
					schema_url: manifestDoc.schema_url
					dependencies: [for field, rows in manifestDoc if field == "dependencies"
						for row in rows {row.schema_url}]
				}
				wire: {
					schema_url: wireDoc.schema_url
					dependencies: [for field, rows in wireDoc if field == "dependencies"
						for row in rows {row}]
				}
			}
		}
	}
}

producerBoundRefinementReport: {
	// Include every proof dependency explicitly even when the root emits
	// few or no binding rows. Do not trust a caller-provided decoded packet.
	producer_identity: {
		root_manifest_sha256:   checkedRootManifest.sha256
		root_definition_sha256: checkedRootDefinition.sha256
		providers: {
			for url, pair in checkedPackages {
				(url): {manifest_sha256: pair.manifest.sha256, wire_sha256: pair.wire.sha256}
			}
		}
	}
	scope: "pinned-local-fixture-report"
	proof: deepMetricRefinementProof & {publication_admitted: false}
}
