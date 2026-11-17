return function()
	local DevModuleTemplate = script:FindFirstAncestor("DevModuleTemplate")

	local JestGlobals = require(DevModuleTemplate.Packages.Dev.JestGlobals)
	local expect = JestGlobals.expect
	local Rhodium = require(DevModuleTemplate.Packages.Dev.Rhodium)
	local withMountedElement = require(DevModuleTemplate.Packages.ExperienceComponents).withMountedElement
	local Roact = require(DevModuleTemplate.Packages.Roact)
	local Counter = require(script.Parent.Counter)

	it("should display 0 by default", function()
		local element = Roact.createElement(Counter)

		withMountedElement(element, function(counter: TextButton)
			expect(counter.Text).toBe("0")
		end)
	end)

	it("should increment the number when clicked", function()
		local element = Roact.createElement(Counter)

		withMountedElement(element, function(counter: TextButton)
			local button = Rhodium.Element.new(counter)
			button:click()

			expect(counter.Text).toBe("1")
		end)
	end)

	it("should increment by a variable amount", function()
		local element = Roact.createElement(Counter, {
			increment = 10,
		})

		withMountedElement(element, function(counter: TextButton)
			local button = Rhodium.Element.new(counter)
			button:click()

			expect(counter.Text).toBe("10")
		end)
	end)
end
