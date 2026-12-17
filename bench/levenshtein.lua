local a, b = "kittenkittenkittenkittenkittenkittenkittenkitten", "sittingsittingsittingsittingsittingsittingsitting"
local row = {}
for j=0,#b do row[j] = j end
for i=1,#a do
    local diagonal = row[0]
    row[0] = i
    for j=1,#b do
        local top = row[j]
        row[j] = math.min(top+1,row[j-1]+1,diagonal+(a:byte(i)==b:byte(j) and 0 or 1))
        diagonal = top
    end
end
return row[#b]
