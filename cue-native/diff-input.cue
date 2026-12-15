@version(v0.18.0)
// SPDX-License-Identifier: Apache-2.0

package registry

import "strings"

publication: schema_url: #SchemaURL
_diffRequiresLocalRegistry: [] & resolvedRegistry.dependencies.direct

#DiffSubjects: [string]: {
	deprecated?: #V2Deprecation
}

#DiffSide: {
	version: string
	categories: {
		registry_attributes: #DiffSubjects
		attribute_groups:    #DiffSubjects
		metrics:             #DiffSubjects
		events:              #DiffSubjects
		spans:               #DiffSubjects
		resources:           #DiffSubjects
	}
}

diffInput: #DiffSide & {
	version: {
		let parts = strings.Split(resolvedRegistry.publication.schema_url, "/")
		parts[len(parts)-1]
	}
	categories: {
		registry_attributes: {for name, item in resolvedRegistry.attributes.local {
			(name): {for k, v in item if k == "deprecated" {
				(k): v...
			}}
		}}
		attribute_groups: {for name, item in _publicAttributeGroups {
			(name): {for k, v in item if k == "deprecated" {
				(k): v...
			}}
		}}
		metrics: {for name, item in resolvedRegistry.metrics {
			(name): {for k, v in item if k == "deprecated" {
				(k): v...
			}}
		}}
		events: {for name, item in resolvedRegistry.events {
			(name): {for k, v in item if k == "deprecated" {
				(k): v...
			}}
		}}
		spans: {for name, item in resolvedRegistry.spans {
			(name): {for k, v in item if k == "deprecated" {
				(k): v...
			}}
		}}
		resources: {for name, item in resolvedRegistry.entities {
			(name): {for k, v in item if k == "deprecated" {
				(k): v...
			}}
		}}
	}
}
