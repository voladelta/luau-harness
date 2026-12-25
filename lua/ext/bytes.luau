-- binary data as text: hex, unhex, base64, unbase64, sha256(data) -> 32 bytes, sha512, sha1, md5, hmac(algo, key, data) with algo "sha256", "sha512", "sha1" or "md5"
--!strict

local M = {}

local band, bnot, bor, bxor = bit32.band, bit32.bnot, bit32.bor, bit32.bxor
local lshift, rshift, lrotate, rrotate = bit32.lshift, bit32.rshift, bit32.lrotate, bit32.rrotate

local check = ext("_check")

local TWO32 = 2 ^ 32

local hex_alphabet = "0123456789abcdef"
local hex_encode: { [number]: number } = {}
local hex_decode: { [number]: number } = {}
for i = 0, 15 do
	local byte = string.byte(hex_alphabet, i + 1)
	hex_encode[i] = byte
	hex_decode[byte] = i
	if i >= 10 then
		hex_decode[byte - 32] = i
	end
end

function M.hex(data: string): string
	check("bytes.hex", data, 1, "data")
	local len = #data
	if len == 0 then
		return ""
	end
	local out = buffer.create(len * 2)
	local o = 0
	for i = 1, len do
		local b = string.byte(data, i)
		buffer.writeu8(out, o, hex_encode[rshift(b, 4)])
		buffer.writeu8(out, o + 1, hex_encode[band(b, 15)])
		o += 2
	end
	return buffer.tostring(out)
end

function M.unhex(text: string): string
	check("bytes.unhex", text, 1, "text")
	local digits = text:gsub("%s", ""):gsub("^0[xX]", "")
	local len = #digits
	if len % 2 ~= 0 then
		error("bytes.unhex: the text is not an even number of hex digits", 0)
	end
	if len == 0 then
		return ""
	end
	local out = buffer.create(len // 2)
	local o = 0
	for i = 1, len, 2 do
		local hi = hex_decode[string.byte(digits, i)]
		local lo = hex_decode[string.byte(digits, i + 1)]
		if not hi or not lo then
			error("bytes.unhex: the text is not an even number of hex digits", 0)
		end
		buffer.writeu8(out, o, hi * 16 + lo)
		o += 1
	end
	return buffer.tostring(out)
end

local alphabet64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
local encode64: { [number]: number } = {}
local decode64: { [number]: number } = { [string.byte("-")] = 62, [string.byte("_")] = 63 }
for i = 1, 64 do
	local byte = string.byte(alphabet64, i)
	encode64[i - 1] = byte
	decode64[byte] = i - 1
end

function M.base64(data: string): string
	check("bytes.base64", data, 1, "data")
	local len = #data
	if len == 0 then
		return ""
	end
	local out = buffer.create(((len + 2) // 3) * 4)
	local o = 0
	for i = 1, len, 3 do
		local a = string.byte(data, i)
		local b = string.byte(data, i + 1) or 0
		local c = string.byte(data, i + 2) or 0
		local n = a * 65536 + b * 256 + c
		buffer.writeu8(out, o, encode64[rshift(n, 18)])
		buffer.writeu8(out, o + 1, encode64[band(rshift(n, 12), 63)])
		buffer.writeu8(out, o + 2, if i + 1 <= len then encode64[band(rshift(n, 6), 63)] else 61)
		buffer.writeu8(out, o + 3, if i + 2 <= len then encode64[band(n, 63)] else 61)
		o += 4
	end
	return buffer.tostring(out)
end

function M.unbase64(text: string): string
	check("bytes.unbase64", text, 1, "text")
	local symbols = text:gsub("%s", ""):gsub("=+$", "")
	local len = #symbols
	if len % 4 == 1 then
		error("bytes.unbase64: the text is cut short", 0)
	end
	if len == 0 then
		return ""
	end
	local out = buffer.create((len * 3) // 4)
	local o = 0
	for i = 1, len, 4 do
		local remain = math.min(4, len - i + 1)
		local n = 0
		for j = 0, 3 do
			local value = 0
			if j < remain then
				local b = string.byte(symbols, i + j)
				local decoded = decode64[b]
				if not decoded then
					error(("bytes.unbase64: %q at %d is not base64"):format(string.char(b), i + j), 0)
				end
				value = decoded
			end
			n = n * 64 + value
		end
		buffer.writeu8(out, o, rshift(n, 16))
		if remain >= 3 then
			buffer.writeu8(out, o + 1, band(rshift(n, 8), 255))
		end
		if remain == 4 then
			buffer.writeu8(out, o + 2, band(n, 255))
		end
		o += remain - 1
	end
	return buffer.tostring(out)
end

local K512 = {
	0x428a2f98, 0xd728ae22, 0x71374491, 0x23ef65cd, 0xb5c0fbcf, 0xec4d3b2f, 0xe9b5dba5, 0x8189dbbc,
	0x3956c25b, 0xf348b538, 0x59f111f1, 0xb605d019, 0x923f82a4, 0xaf194f9b, 0xab1c5ed5, 0xda6d8118,
	0xd807aa98, 0xa3030242, 0x12835b01, 0x45706fbe, 0x243185be, 0x4ee4b28c, 0x550c7dc3, 0xd5ffb4e2,
	0x72be5d74, 0xf27b896f, 0x80deb1fe, 0x3b1696b1, 0x9bdc06a7, 0x25c71235, 0xc19bf174, 0xcf692694,
	0xe49b69c1, 0x9ef14ad2, 0xefbe4786, 0x384f25e3, 0x0fc19dc6, 0x8b8cd5b5, 0x240ca1cc, 0x77ac9c65,
	0x2de92c6f, 0x592b0275, 0x4a7484aa, 0x6ea6e483, 0x5cb0a9dc, 0xbd41fbd4, 0x76f988da, 0x831153b5,
	0x983e5152, 0xee66dfab, 0xa831c66d, 0x2db43210, 0xb00327c8, 0x98fb213f, 0xbf597fc7, 0xbeef0ee4,
	0xc6e00bf3, 0x3da88fc2, 0xd5a79147, 0x930aa725, 0x06ca6351, 0xe003826f, 0x14292967, 0x0a0e6e70,
	0x27b70a85, 0x46d22ffc, 0x2e1b2138, 0x5c26c926, 0x4d2c6dfc, 0x5ac42aed, 0x53380d13, 0x9d95b3df,
	0x650a7354, 0x8baf63de, 0x766a0abb, 0x3c77b2a8, 0x81c2c92e, 0x47edaee6, 0x92722c85, 0x1482353b,
	0xa2bfe8a1, 0x4cf10364, 0xa81a664b, 0xbc423001, 0xc24b8b70, 0xd0f89791, 0xc76c51a3, 0x0654be30,
	0xd192e819, 0xd6ef5218, 0xd6990624, 0x5565a910, 0xf40e3585, 0x5771202a, 0x106aa070, 0x32bbd1b8,
	0x19a4c116, 0xb8d2d0c8, 0x1e376c08, 0x5141ab53, 0x2748774c, 0xdf8eeb99, 0x34b0bcb5, 0xe19b48a8,
	0x391c0cb3, 0xc5c95a63, 0x4ed8aa4a, 0xe3418acb, 0x5b9cca4f, 0x7763e373, 0x682e6ff3, 0xd6b2b8a3,
	0x748f82ee, 0x5defb2fc, 0x78a5636f, 0x43172f60, 0x84c87814, 0xa1f0ab72, 0x8cc70208, 0x1a6439ec,
	0x90befffa, 0x23631e28, 0xa4506ceb, 0xde82bde9, 0xbef9a3f7, 0xb2c67915, 0xc67178f2, 0xe372532b,
	0xca273ece, 0xea26619c, 0xd186b8c7, 0x21c0c207, 0xeada7dd6, 0xcde0eb1e, 0xf57d4f7f, 0xee6ed178,
	0x06f067aa, 0x72176fba, 0x0a637dc5, 0xa2c898a6, 0x113f9804, 0xbef90dae, 0x1b710b35, 0x131c471b,
	0x28db77f5, 0x23047d84, 0x32caab7b, 0x40c72493, 0x3c9ebe0a, 0x15c9bebc, 0x431d67c4, 0x9c100d4c,
	0x4cc5d4be, 0xcb3e42b6, 0x597f299c, 0xfc657e2a, 0x5fcb6fab, 0x3ad6faec, 0x6c44198c, 0x4a475817,
}

local function pad64(data: string, fmt: string): string
	return data .. "\128" .. string.rep("\0", (55 - #data) % 64) .. string.pack(fmt .. "I8", #data * 8)
end

local function load_words(buf: string, offset: number, fmt: string, count: number, out: { number })
	for i = 1, count do
		out[i] = string.unpack(fmt .. "I4", buf, offset + (i - 1) * 4) :: number
	end
end

local function pack_words(words: { number }, fmt: string): string
	return string.pack(fmt .. string.rep("I4", #words), table.unpack(words))
end

function M.sha256(data: string): string
	check("bytes.sha256", data, 1, "data")
	local padded = pad64(data, ">")
	local h = { 0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19 }
	local w = table.create(64, 0)
	for block = 1, #padded, 64 do
		load_words(padded, block, ">", 16, w)
		for i = 17, 64 do
			local s0 = bxor(rrotate(w[i - 15], 7), rrotate(w[i - 15], 18), rshift(w[i - 15], 3))
			local s1 = bxor(rrotate(w[i - 2], 17), rrotate(w[i - 2], 19), rshift(w[i - 2], 10))
			w[i] = (w[i - 16] + s0 + w[i - 7] + s1) % TWO32
		end
		local a, b, c, d, e, f, g, hh = h[1], h[2], h[3], h[4], h[5], h[6], h[7], h[8]
		for i = 1, 64 do
			local s1 = bxor(rrotate(e, 6), rrotate(e, 11), rrotate(e, 25))
			local choice = bxor(band(e, f), band(bnot(e), g))
			local t1 = hh + s1 + choice + K512[2 * i - 1] + w[i]
			local s0 = bxor(rrotate(a, 2), rrotate(a, 13), rrotate(a, 22))
			local majority = bxor(band(a, b), band(a, c), band(b, c))
			hh, g, f, e, d, c, b, a = g, f, e, (d + t1) % TWO32, c, b, a, (t1 + s0 + majority) % TWO32
		end
		h[1] = (h[1] + a) % TWO32
		h[2] = (h[2] + b) % TWO32
		h[3] = (h[3] + c) % TWO32
		h[4] = (h[4] + d) % TWO32
		h[5] = (h[5] + e) % TWO32
		h[6] = (h[6] + f) % TWO32
		h[7] = (h[7] + g) % TWO32
		h[8] = (h[8] + hh) % TWO32
	end
	return pack_words(h, ">")
end

local function add64_2(ah: number, al: number, bh: number, bl: number): (number, number)
	local lo = al + bl
	return (ah + bh + lo // TWO32) % TWO32, lo % TWO32
end

local function add64_4(
	ah: number, al: number, bh: number, bl: number,
	ch: number, cl: number, dh: number, dl: number
): (number, number)
	local lo = al + bl + cl + dl
	return (ah + bh + ch + dh + lo // TWO32) % TWO32, lo % TWO32
end

local function add64_5(
	ah: number, al: number, bh: number, bl: number,
	ch: number, cl: number, dh: number, dl: number,
	eh: number, el: number
): (number, number)
	local lo = al + bl + cl + dl + el
	return (ah + bh + ch + dh + eh + lo // TWO32) % TWO32, lo % TWO32
end

local function rotr64(hi: number, lo: number, n: number): (number, number)
	if n >= 32 then
		hi, lo, n = lo, hi, n - 32
	end
	if n == 0 then
		return hi, lo
	end
	return bor(rshift(hi, n), lshift(lo, 32 - n)), bor(rshift(lo, n), lshift(hi, 32 - n))
end

local function sigma64(hi: number, lo: number, r1: number, r2: number, r3: number, shift: boolean?): (number, number)
	local a1h, a1l = rotr64(hi, lo, r1)
	local a2h, a2l = rotr64(hi, lo, r2)
	local a3h, a3l
	if shift then
		a3h, a3l = rshift(hi, r3), bor(rshift(lo, r3), lshift(hi, 32 - r3))
	else
		a3h, a3l = rotr64(hi, lo, r3)
	end
	return bxor(a1h, a2h, a3h), bxor(a1l, a2l, a3l :: number)
end

function M.sha512(data: string): string
	check("bytes.sha512", data, 1, "data")
	local padded = data
		.. "\128"
		.. string.rep("\0", (111 - #data) % 128)
		.. string.pack(">I8I8", 0, #data * 8)
	local h = {
		0x6a09e667, 0xf3bcc908, 0xbb67ae85, 0x84caa73b, 0x3c6ef372, 0xfe94f82b, 0xa54ff53a, 0x5f1d36f1,
		0x510e527f, 0xade682d1, 0x9b05688c, 0x2b3e6c1f, 0x1f83d9ab, 0xfb41bd6b, 0x5be0cd19, 0x137e2179,
	}
	local w = table.create(160, 0)
	for block = 1, #padded, 128 do
		load_words(padded, block, ">", 32, w)
		for t = 17, 80 do
			local s0h, s0l = sigma64(w[2 * t - 31], w[2 * t - 30], 1, 8, 7, true)
			local s1h, s1l = sigma64(w[2 * t - 5], w[2 * t - 4], 19, 61, 6, true)
			w[2 * t - 1], w[2 * t] = add64_4(
				w[2 * t - 33], w[2 * t - 32], s0h, s0l,
				w[2 * t - 15], w[2 * t - 14], s1h, s1l
			)
		end
		local v = table.clone(h)
		for t = 1, 80 do
			local eh, el = v[9], v[10]
			local s1h, s1l = sigma64(eh, el, 14, 18, 41)
			local chh = bxor(band(eh, v[11]), band(bnot(eh), v[13]))
			local chl = bxor(band(el, v[12]), band(bnot(el), v[14]))
			local t1h, t1l = add64_5(v[15], v[16], s1h, s1l, chh, chl, K512[2 * t - 1], K512[2 * t], w[2 * t - 1], w[2 * t])
			local ah, al = v[1], v[2]
			local s0h, s0l = sigma64(ah, al, 28, 34, 39)
			local mah = bxor(band(ah, v[3]), band(ah, v[5]), band(v[3], v[5]))
			local mal = bxor(band(al, v[4]), band(al, v[6]), band(v[4], v[6]))
			local t2h, t2l = add64_2(s0h, s0l, mah, mal)
			for i = 15, 3, -2 do
				v[i], v[i + 1] = v[i - 2], v[i - 1]
			end
			v[9], v[10] = add64_2(v[9], v[10], t1h, t1l)
			v[1], v[2] = add64_2(t1h, t1l, t2h, t2l)
		end
		for i = 1, 16, 2 do
			h[i], h[i + 1] = add64_2(h[i], h[i + 1], v[i], v[i + 1])
		end
	end
	return pack_words(h, ">")
end

function M.sha1(data: string): string
	check("bytes.sha1", data, 1, "data")
	local padded = pad64(data, ">")
	local h = { 0x67452301, 0xefcdab89, 0x98badcfe, 0x10325476, 0xc3d2e1f0 }
	local w = table.create(80, 0)
	for block = 1, #padded, 64 do
		load_words(padded, block, ">", 16, w)
		for i = 17, 80 do
			w[i] = lrotate(bxor(w[i - 3], w[i - 8], w[i - 14], w[i - 16]), 1)
		end
		local a, b, c, d, e = h[1], h[2], h[3], h[4], h[5]
		for i = 1, 80 do
			local f, k
			if i <= 20 then
				f, k = bor(band(b, c), band(bnot(b), d)), 0x5a827999
			elseif i <= 40 then
				f, k = bxor(b, c, d), 0x6ed9eba1
			elseif i <= 60 then
				f, k = bor(band(b, c), band(b, d), band(c, d)), 0x8f1bbcdc
			else
				f, k = bxor(b, c, d), 0xca62c1d6
			end
			a, b, c, d, e = (lrotate(a, 5) + f + e + k + w[i]) % TWO32, a, lrotate(b, 30), c, d
		end
		h[1] = (h[1] + a) % TWO32
		h[2] = (h[2] + b) % TWO32
		h[3] = (h[3] + c) % TWO32
		h[4] = (h[4] + d) % TWO32
		h[5] = (h[5] + e) % TWO32
	end
	return pack_words(h, ">")
end

local MD5_K = table.create(64, 0)
for i = 1, 64 do
	MD5_K[i] = math.floor(math.abs(math.sin(i)) * TWO32)
end
local MD5_S = { { 7, 12, 17, 22 }, { 5, 9, 14, 20 }, { 4, 11, 16, 23 }, { 6, 10, 15, 21 } }

function M.md5(data: string): string
	check("bytes.md5", data, 1, "data")
	local padded = pad64(data, "<")
	local h = { 0x67452301, 0xefcdab89, 0x98badcfe, 0x10325476 }
	local m = table.create(16, 0)
	for block = 1, #padded, 64 do
		load_words(padded, block, "<", 16, m)
		local a, b, c, d = h[1], h[2], h[3], h[4]
		for i = 0, 63 do
			local f, g
			if i < 16 then
				f, g = bor(band(b, c), band(bnot(b), d)), i
			elseif i < 32 then
				f, g = bor(band(d, b), band(bnot(d), c)), (5 * i + 1) % 16
			elseif i < 48 then
				f, g = bxor(b, c, d), (3 * i + 5) % 16
			else
				f, g = bxor(c, bor(b, bnot(d))), (7 * i) % 16
			end
			local sum = (a + f + MD5_K[i + 1] + m[g + 1]) % TWO32
			a, b, c, d = d, (b + lrotate(sum, MD5_S[i // 16 + 1][i % 4 + 1])) % TWO32, b, c
		end
		h[1] = (h[1] + a) % TWO32
		h[2] = (h[2] + b) % TWO32
		h[3] = (h[3] + c) % TWO32
		h[4] = (h[4] + d) % TWO32
	end
	return pack_words(h, "<")
end

local HASHES: { [string]: { hash: (string) -> string, block: number } } = {
	sha256 = { hash = M.sha256, block = 64 },
	sha512 = { hash = M.sha512, block = 128 },
	sha1 = { hash = M.sha1, block = 64 },
	md5 = { hash = M.md5, block = 64 },
}

function M.hmac(algo: string, key: string, data: string): string
	check("bytes.hmac", algo, 1, "algo")
	check("bytes.hmac", key, 2, "key")
	check("bytes.hmac", data, 3, "data")
	local chosen = HASHES[algo]
	if not chosen then
		error(("bytes.hmac: %q is not sha256, sha512, sha1 or md5"):format(algo), 0)
	end
	local block = chosen.block
	if #key > block then
		key = chosen.hash(key)
	end
	local function mask(pad: number): string
		local out = buffer.create(block)
		for i = 1, block do
			buffer.writeu8(out, i - 1, bxor(string.byte(key, i) or 0, pad))
		end
		return buffer.tostring(out)
	end
	return chosen.hash(mask(0x5c) .. chosen.hash(mask(0x36) .. data))
end

return M
