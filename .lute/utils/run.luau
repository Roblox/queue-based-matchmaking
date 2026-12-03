local io = require("@std/io")
local process = require("@std/process")

return function(command: { string })
	-- io.write is unbuffered; print would land after the command's output in CI logs.
	io.write(`> {table.concat(command, " ")}\n`)
	local result = process.run(command, { stdio = "inherit" })
	if not result.ok then
		error(`{command[1]} failed with exit code {result.exitcode}`)
	end
end
