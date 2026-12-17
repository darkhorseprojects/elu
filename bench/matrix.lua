local a, b, sum = {}, {}, 0
for i=0,255 do a[i],b[i] = i%11,i%7 end
for i=0,15 do
    for j=0,15 do
        local cell = 0
        for k=0,15 do cell = cell + a[i*16+k]*b[k*16+j] end
        sum = sum + cell
    end
end
return sum
