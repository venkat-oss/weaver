package registry

registry: {
	attributes: {
		"app.units":  {stability: "development", brief: "Float source.", type: "double", examples: [4.0, 5.125], note: "Audit note."}
		"app.offset": {examples: [9007199254740993], deprecated: {reason: "uncategorized", note: "Historic."}, type: "int", note: "", brief: "Int source.", stability: "stable"}
		"app.kind": {annotations: {value: {unbounded_size: true}}
			brief:       "Kind."
			deprecated:  {reason: "obsoleted", note: "Switch."}
			stability:   "development"
			type: members: [{id: "alpha", stability: "stable"}, {id: "beta", value: "b", stability: "stable"}]}
		"other.plain": {stability: "stable", note: "A.", type: "string", brief: "Other.", annotations: {}}
	}
	metrics: {
		"app.count": {brief: "Counts.", instrument: "counter", stability: "stable", unit: "1"}
	}
}
registry: attributes: "app.hidden": {
	type:      "string"
	brief:     "Hidden for generation."
	stability: "stable"
	annotations: code_generation: exclude: true
}
