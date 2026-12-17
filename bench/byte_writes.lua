local data, sum = {}, 0
for i=0,65535 do
    data[i] = i & 255
    sum = sum + data[i]
end
return sum
