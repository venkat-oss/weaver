@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0

package registry

actualResolved:   _
expectedResolved: _
actualManifest:   _
expectedManifest: _
downstream:       _
downstreamRef:    downstream.registry.metrics[0].attributes[0]
downstreamAttr:   downstream.attribute_catalog[downstreamRef.base]

packageParity: true & (actualResolved == expectedResolved) & (actualManifest == expectedManifest)
consumed: true & (
	downstream.registry.metrics[0].name == "app.request.count" &&
	downstreamRef.requirement_level == "required" &&
	downstreamAttr.key == "server.port" &&
	downstreamAttr.type == "int" &&
	downstreamAttr.examples == [80, 8080, 443] &&
	downstream.dependencies == ["https://test.example/schemas/1.0.0"])
