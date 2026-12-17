local xs, sum = {}, 0
for i=0,255 do xs[i] = i*137%257 end
for i=1,255 do
    local v,j = xs[i],i
    while j>0 and xs[j-1]>v do xs[j]=xs[j-1]; j=j-1 end
    xs[j]=v
end
for i=0,255 do sum=sum+i*xs[i] end
return sum
