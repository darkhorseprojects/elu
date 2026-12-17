local function mix(i) return (i+17) ~ 31 end
local sum = 0
for i=0,99999 do sum = sum + mix(i) end
return sum
