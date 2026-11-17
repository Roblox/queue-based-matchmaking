local DevModuleTemplate = script:FindFirstAncestor("DevModuleTemplate")

local Roact = require(DevModuleTemplate.Packages.Roact)
local Counter = require(script.Parent.Counter)

local controls = {
	increment = 1,
}

type Props = {
	controls: typeof(controls),
}

return {
	summary = "A button that counts up every time it is clicked",
	controls = controls,
	story = function(props: Props)
		return Roact.createElement(Counter, {
			increment = props.controls.increment,
		})
	end,
}
