local DevModuleTemplate = script:FindFirstAncestor("DevModuleTemplate")

local Roact = require(DevModuleTemplate.Packages.Roact)

Roact.setGlobalConfig({
	elementTracing = true,
	propValidation = true,
})

return {
	name = DevModuleTemplate.Name,
	storyRoots = { DevModuleTemplate.Components },
	roact = Roact,
}
