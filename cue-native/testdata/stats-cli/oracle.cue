// SPDX-License-Identifier: Apache-2.0

package registry

import "list"

actual:   _
expected: _

#Normalized: {
	report: _
	result: {
		version:     report.version
		refinements: report.refinements
		registry: {
			for k, v in report.registry if k != "metrics" {(k): v}
			metrics: {
				for k, v in report.registry.metrics if k != "metric_names" {(k): v}
				metric_names: list.SortStrings(report.registry.metrics.metric_names)
			}
		}
	}
}

parity: true & ((#Normalized & {report: actual}).result == (#Normalized & {report: expected}).result)
