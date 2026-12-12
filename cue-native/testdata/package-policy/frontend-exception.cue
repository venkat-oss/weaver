@version(v0.17.0)
// SPDX-License-Identifier: Apache-2.0

package registry

packagePolicy: exclude: [{
	id:          "forbidden_required_metric_attribute"
	signal_type: "metric"
	signal_name: "demo.frontend.duration"
}]
