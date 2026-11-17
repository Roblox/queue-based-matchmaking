return function()
	local DevModuleTemplate = script:FindFirstAncestor("DevModuleTemplate")

	local JestGlobals = require(DevModuleTemplate.Packages.Dev.JestGlobals)
	local expect = JestGlobals.expect
	local greet = require(script.Parent.Greet)

	-- Check out Jest for the full API
	-- http://roblox.github.io/jest-roblox

	it("should use a default name", function()
		expect(greet()).toBe("Hello, World!")
	end)

	it("should greet the name given", function()
		expect(greet("Jane Doe")).toBe("Hello, Jane Doe!")
	end)
end
