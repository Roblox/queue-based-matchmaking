local DevModuleTemplate = script:FindFirstAncestor("DevModuleTemplate")

local Roact = require(DevModuleTemplate.Packages.Roact)

local Counter = Roact.Component:extend("Counter")

Counter.defaultProps = {
	increment = 1,
}

function Counter:init()
	self.count, self.setCount = Roact.createBinding(0)

	self.increment = function()
		self.setCount(self.count:getValue() + self.props.increment)
	end
end

function Counter:render()
	return Roact.createElement("TextButton", {
		Text = self.count,
		Size = UDim2.fromOffset(200, 80),
		[Roact.Event.Activated] = self.increment,
	})
end

return Counter
