package kraken

@(private)
lzb_length :: proc(src:[]u8,at:^int) -> (n:int,err:Error) {
    if at^>=len(src) {return 0,.Truncated}
    n=int(src[at^])
    at^+=1
    if n>=192 {
        if at^>=len(src) {return 0,.Truncated}
        n=(n-192)*256+int(src[at^])
        at^+=1
    }
    return
}

// The low nibble counts literals. The high nibble counts match bytes beyond four.
// Escape matches encode either a three-bit distance or an extended length.
@(private)
lzb16 :: proc(src,dst:[]u8,start,end:int) -> Error {
    at,out:=0,start
    for out<end {
        if at>=len(src) {return .Truncated}
        control:=int(src[at])
        at+=1
        literals:=control&15
        if literals==15 {
            extra:=lzb_length(src,&at) or_return
            literals+=extra
        } else if literals>=9 {
            // The encoder rounds the last short literal run up to nine.
            literals=min(literals,end-out)
        }
        if literals>end-out || literals>len(src)-at {return .Malformed}
        copy(dst[out:][:literals],src[at:][:literals])
        at+=literals
        out+=literals
        if out==end {break}
        count:=(control>>4)+4
        distance:=0
        extended:=false
        if count==19 {
            if at>=len(src) {return .Truncated}
            b:=int(src[at])
            at+=1
            if b>=128 {
                distance=b&7
                if distance==0 {return .Malformed}
                count=4+((b>>3)&15)
                extended=count==19
            } else {
                count+=b
                extended=b==127
            }
        }
        if distance==0 {
            if len(src)-at<2 {return .Truncated}
            distance=int(src[at])|int(src[at+1])<<8
            at+=2
        }
        if extended {
            extra:=lzb_length(src,&at) or_return
            count+=extra
        }
        if distance<=0 || distance>out || count>=end-out {return .Malformed}
        for i in 0..<count {dst[out+i]=dst[out+i-distance]}
        out+=count
    }
    return .None if at==len(src) else .Malformed
}
