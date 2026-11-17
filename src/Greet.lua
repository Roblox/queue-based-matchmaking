-- This is an example of unit testing. The function in this file takes input and
-- returns a string based on the input. Check out Example.spec.lua to see how we
-- test this.

local function greet(name: string?)
	local nameToGreet = if name then name else "World"
	return "Hello, " .. nameToGreet .. "!"
end

return greet
