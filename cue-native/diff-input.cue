// SPDX-License-Identifier: Apache-2.0

package registry

import "strings"

publication: schema_url: #SchemaURL
_diffRequiresLocalRegistry: [] & _directDependencyURLs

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
		let parts = strings.Split(publication.schema_url, "/")
		parts[len(parts)-1]
	}
	categories: {
		registry_attributes: {for name, item in registry.attributes {(name): {for k, v in item if k == "deprecated" {(k): v}}}}
		attribute_groups: {}
		metrics: {for name, item in output {(name): {for k, v in item if k == "deprecated" {(k): v}}}}
		events: {for name, item in eventOutput {(name): {for k, v in item if k == "deprecated" {(k): v}}}}
		spans: {for name, item in spanOutput {(name): {for k, v in item if k == "deprecated" {(k): v}}}}
		resources: {for name, item in entityOutput {(name): {for k, v in item if k == "deprecated" {(k): v}}}}
	}
}
