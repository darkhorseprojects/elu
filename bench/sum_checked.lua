local s = 0
for i=0,99999 do
    local next = s+i
    assert(next>=s)
    s = next
end
return s
