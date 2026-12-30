-- binary data as text: hex, unhex, base64, unbase64, sha256(data) -> 32 bytes, sha512, sha1, md5, hmac(algo, key, data) with algo "sha256", "sha512", "sha1" or "md5"
--!strict

local M = {}

local band, bnot, bor, bxor = bit32.band, bit32.bnot, bit32.bor, bit32.bxor
local lshift, rshift, lrotate, rrotate, byteswap = bit32.lshift, bit32.rshift, bit32.lrotate, bit32.rrotate, bit32.byteswap
local readu8, writeu8, writeu16, readu32, writeu32 = buffer.readu8, buffer.writeu8, buffer.writeu16, buffer.readu32, buffer.writeu32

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
local hex_pair_u16: { [number]: number } = table.create(256, 0)
for b = 0, 255 do
	hex_pair_u16[b] = hex_encode[rshift(b, 4)] + hex_encode[band(b, 15)] * 256
end

function M.hex(data: string): string
	check("bytes.hex", data, 1, "data")
	local len = #data
	if len == 0 then
		return ""
	end
	local src = buffer.fromstring(data)
	local out = buffer.create(len * 2)
	local o = 0
	for i = 0, len - 1 do
		writeu16(out, o, hex_pair_u16[readu8(src, i)])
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
	local src = buffer.fromstring(digits)
	local out = buffer.create(len // 2)
	local o = 0
	for i = 0, len - 1, 2 do
		local hi = hex_decode[readu8(src, i)]
		local lo = hex_decode[readu8(src, i + 1)]
		if not hi or not lo then
			error("bytes.unhex: the text is not an even number of hex digits", 0)
		end
		writeu8(out, o, hi * 16 + lo)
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
	local src = buffer.fromstring(data)
	local out = buffer.create(((len + 2) // 3) * 4)
	local full = (len // 3) * 3
	local o = 0
	for i = 0, full - 1, 3 do
		local n = readu8(src, i) * 65536 + readu8(src, i + 1) * 256 + readu8(src, i + 2)
		writeu8(out, o, encode64[rshift(n, 18)])
		writeu8(out, o + 1, encode64[band(rshift(n, 12), 63)])
		writeu8(out, o + 2, encode64[band(rshift(n, 6), 63)])
		writeu8(out, o + 3, encode64[band(n, 63)])
		o += 4
	end
	local remain = len - full
	if remain == 1 then
		local n = readu8(src, full) * 65536
		writeu8(out, o, encode64[rshift(n, 18)])
		writeu8(out, o + 1, encode64[band(rshift(n, 12), 63)])
		writeu8(out, o + 2, 61)
		writeu8(out, o + 3, 61)
	elseif remain == 2 then
		local n = readu8(src, full) * 65536 + readu8(src, full + 1) * 256
		writeu8(out, o, encode64[rshift(n, 18)])
		writeu8(out, o + 1, encode64[band(rshift(n, 12), 63)])
		writeu8(out, o + 2, encode64[band(rshift(n, 6), 63)])
		writeu8(out, o + 3, 61)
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
	local src = buffer.fromstring(symbols)
	local out = buffer.create((len * 3) // 4)
	local full = (len // 4) * 4
	local o = 0
	for i = 0, full - 1, 4 do
		local b0, b1, b2, b3 = readu8(src, i), readu8(src, i + 1), readu8(src, i + 2), readu8(src, i + 3)
		local d0, d1, d2, d3 = decode64[b0], decode64[b1], decode64[b2], decode64[b3]
		if not d0 then
			error(("bytes.unbase64: %q at %d is not base64"):format(string.char(b0), i + 1), 0)
		elseif not d1 then
			error(("bytes.unbase64: %q at %d is not base64"):format(string.char(b1), i + 2), 0)
		elseif not d2 then
			error(("bytes.unbase64: %q at %d is not base64"):format(string.char(b2), i + 3), 0)
		elseif not d3 then
			error(("bytes.unbase64: %q at %d is not base64"):format(string.char(b3), i + 4), 0)
		end
		local n = d0 * 262144 + d1 * 4096 + d2 * 64 + d3
		writeu8(out, o, rshift(n, 16))
		writeu8(out, o + 1, band(rshift(n, 8), 255))
		writeu8(out, o + 2, band(n, 255))
		o += 3
	end
	local remain = len - full
	if remain > 0 then
		local n = 0
		for j = 0, 3 do
			local value = 0
			if j < remain then
				local b = readu8(src, full + j)
				local decoded = decode64[b]
				if not decoded then
					error(("bytes.unbase64: %q at %d is not base64"):format(string.char(b), full + j + 1), 0)
				end
				value = decoded
			end
			n = n * 64 + value
		end
		writeu8(out, o, rshift(n, 16))
		if remain == 3 then
			writeu8(out, o + 1, band(rshift(n, 8), 255))
		end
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

local K256 = table.create(64, 0)
for i = 1, 64 do
	K256[i] = K512[2 * i - 1]
end

local function pad64(data: string, fmt: string): buffer
	local padded = data .. "\128" .. string.rep("\0", (55 - #data) % 64) .. string.pack(fmt .. "I8", #data * 8)
	return buffer.fromstring(padded)
end

local function read_be_words(buf: buffer, offset: number, count: number, out: { number })
	for i = 1, count do
		out[i] = byteswap(readu32(buf, offset + (i - 1) * 4))
	end
end

local function read_le_words(buf: buffer, offset: number, count: number, out: { number })
	for i = 1, count do
		out[i] = readu32(buf, offset + (i - 1) * 4)
	end
end

local function pack_words(words: { number }, big_endian: boolean): string
	local count = #words
	local out = buffer.create(count * 4)
	for i = 1, count do
		local word = words[i]
		writeu32(out, (i - 1) * 4, if big_endian then byteswap(word) else word)
	end
	return buffer.tostring(out)
end

function M.sha256(data: string): string
	check("bytes.sha256", data, 1, "data")
	local buf = pad64(data, ">")
	local total = buffer.len(buf)
	local h1, h2, h3, h4 = 0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a
	local h5, h6, h7, h8 = 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19
	local w = table.create(64, 0)
	for block = 0, total - 1, 64 do
		read_be_words(buf, block, 16, w)
		for i = 17, 64 do
			local w15 = w[i - 15]
			local w2 = w[i - 2]
			local s0 = bxor(rrotate(w15, 7), rrotate(w15, 18), rshift(w15, 3))
			local s1 = bxor(rrotate(w2, 17), rrotate(w2, 19), rshift(w2, 10))
			w[i] = band(w[i - 16] + s0 + w[i - 7] + s1, 0xFFFFFFFF)
		end
		local a, b, c, d, e, f, g, hh = h1, h2, h3, h4, h5, h6, h7, h8
		for i = 1, 64 do
			local s1 = bxor(rrotate(e, 6), rrotate(e, 11), rrotate(e, 25))
			local choice = bxor(band(e, f), band(bnot(e), g))
			local t1 = hh + s1 + choice + K256[i] + w[i]
			local s0 = bxor(rrotate(a, 2), rrotate(a, 13), rrotate(a, 22))
			local majority = bxor(band(a, b), band(a, c), band(b, c))
			local next_e = band(d + t1, 0xFFFFFFFF)
			local next_a = band(t1 + s0 + majority, 0xFFFFFFFF)
			hh, g, f, e, d, c, b, a = g, f, e, next_e, c, b, a, next_a
		end
		h1 = band(h1 + a, 0xFFFFFFFF)
		h2 = band(h2 + b, 0xFFFFFFFF)
		h3 = band(h3 + c, 0xFFFFFFFF)
		h4 = band(h4 + d, 0xFFFFFFFF)
		h5 = band(h5 + e, 0xFFFFFFFF)
		h6 = band(h6 + f, 0xFFFFFFFF)
		h7 = band(h7 + g, 0xFFFFFFFF)
		h8 = band(h8 + hh, 0xFFFFFFFF)
	end
	return pack_words({ h1, h2, h3, h4, h5, h6, h7, h8 }, true)
end

local function add64_2(ah: number, al: number, bh: number, bl: number): (number, number)
	local lo = al + bl
	return band(ah + bh + lo // TWO32, 0xFFFFFFFF), band(lo, 0xFFFFFFFF)
end

local function add64_4(
	ah: number, al: number, bh: number, bl: number,
	ch: number, cl: number, dh: number, dl: number
): (number, number)
	local lo = al + bl + cl + dl
	return band(ah + bh + ch + dh + lo // TWO32, 0xFFFFFFFF), band(lo, 0xFFFFFFFF)
end

local function add64_5(
	ah: number, al: number, bh: number, bl: number,
	ch: number, cl: number, dh: number, dl: number,
	eh: number, el: number
): (number, number)
	local lo = al + bl + cl + dl + el
	return band(ah + bh + ch + dh + eh + lo // TWO32, 0xFFFFFFFF), band(lo, 0xFFFFFFFF)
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
	local buf = buffer.fromstring(
		data
			.. "\128"
			.. string.rep("\0", (111 - #data) % 128)
			.. string.pack(">I8I8", 0, #data * 8)
	)
	local total = buffer.len(buf)
	local h = {
		0x6a09e667, 0xf3bcc908, 0xbb67ae85, 0x84caa73b, 0x3c6ef372, 0xfe94f82b, 0xa54ff53a, 0x5f1d36f1,
		0x510e527f, 0xade682d1, 0x9b05688c, 0x2b3e6c1f, 0x1f83d9ab, 0xfb41bd6b, 0x5be0cd19, 0x137e2179,
	}
	local w = table.create(160, 0)
	for block = 0, total - 1, 128 do
		read_be_words(buf, block, 32, w)
		for t = 17, 80 do
			local idx = 2 * t
			local s0h, s0l = sigma64(w[idx - 31], w[idx - 30], 1, 8, 7, true)
			local s1h, s1l = sigma64(w[idx - 5], w[idx - 4], 19, 61, 6, true)
			w[idx - 1], w[idx] = add64_4(
				w[idx - 33], w[idx - 32], s0h, s0l,
				w[idx - 15], w[idx - 14], s1h, s1l
			)
		end
		local ah, al, bh, bl = h[1], h[2], h[3], h[4]
		local ch, cl, dh, dl = h[5], h[6], h[7], h[8]
		local eh, el, fh, fl = h[9], h[10], h[11], h[12]
		local gh, gl, hh, hl = h[13], h[14], h[15], h[16]
		for t = 1, 80 do
			local idx = 2 * t
			local s1h, s1l = sigma64(eh, el, 14, 18, 41)
			local chh = bxor(band(eh, fh), band(bnot(eh), gh))
			local chl = bxor(band(el, fl), band(bnot(el), gl))
			local t1h, t1l = add64_5(hh, hl, s1h, s1l, chh, chl, K512[idx - 1], K512[idx], w[idx - 1], w[idx])
			local s0h, s0l = sigma64(ah, al, 28, 34, 39)
			local mah = bxor(band(ah, bh), band(ah, ch), band(bh, ch))
			local mal = bxor(band(al, bl), band(al, cl), band(bl, cl))
			local t2h, t2l = add64_2(s0h, s0l, mah, mal)
			hh, hl = gh, gl
			gh, gl = fh, fl
			fh, fl = eh, el
			eh, el = add64_2(dh, dl, t1h, t1l)
			dh, dl = ch, cl
			ch, cl = bh, bl
			bh, bl = ah, al
			ah, al = add64_2(t1h, t1l, t2h, t2l)
		end
		h[1], h[2] = add64_2(h[1], h[2], ah, al)
		h[3], h[4] = add64_2(h[3], h[4], bh, bl)
		h[5], h[6] = add64_2(h[5], h[6], ch, cl)
		h[7], h[8] = add64_2(h[7], h[8], dh, dl)
		h[9], h[10] = add64_2(h[9], h[10], eh, el)
		h[11], h[12] = add64_2(h[11], h[12], fh, fl)
		h[13], h[14] = add64_2(h[13], h[14], gh, gl)
		h[15], h[16] = add64_2(h[15], h[16], hh, hl)
	end
	return pack_words(h, true)
end

function M.sha1(data: string): string
	check("bytes.sha1", data, 1, "data")
	local buf = pad64(data, ">")
	local total = buffer.len(buf)
	local h1, h2, h3, h4, h5 = 0x67452301, 0xefcdab89, 0x98badcfe, 0x10325476, 0xc3d2e1f0
	local w = table.create(80, 0)
	for block = 0, total - 1, 64 do
		read_be_words(buf, block, 16, w)
		for i = 17, 80 do
			w[i] = lrotate(bxor(w[i - 3], w[i - 8], w[i - 14], w[i - 16]), 1)
		end
		local a, b, c, d, e = h1, h2, h3, h4, h5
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
			a, b, c, d, e = band(lrotate(a, 5) + f + e + k + w[i], 0xFFFFFFFF), a, lrotate(b, 30), c, d
		end
		h1 = band(h1 + a, 0xFFFFFFFF)
		h2 = band(h2 + b, 0xFFFFFFFF)
		h3 = band(h3 + c, 0xFFFFFFFF)
		h4 = band(h4 + d, 0xFFFFFFFF)
		h5 = band(h5 + e, 0xFFFFFFFF)
	end
	return pack_words({ h1, h2, h3, h4, h5 }, true)
end

local MD5_K = table.create(64, 0)
for i = 1, 64 do
	MD5_K[i] = math.floor(math.abs(math.sin(i)) * TWO32)
end
local MD5_S = { { 7, 12, 17, 22 }, { 5, 9, 14, 20 }, { 4, 11, 16, 23 }, { 6, 10, 15, 21 } }
local MD5_SHIFT = table.create(64, 0)
for i = 0, 63 do
	MD5_SHIFT[i + 1] = MD5_S[i // 16 + 1][i % 4 + 1]
end

function M.md5(data: string): string
	check("bytes.md5", data, 1, "data")
	local buf = pad64(data, "<")
	local total = buffer.len(buf)
	local h1, h2, h3, h4 = 0x67452301, 0xefcdab89, 0x98badcfe, 0x10325476
	local m = table.create(16, 0)
	for block = 0, total - 1, 64 do
		read_le_words(buf, block, 16, m)
		local a, b, c, d = h1, h2, h3, h4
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
			local sum = band(a + f + MD5_K[i + 1] + m[g + 1], 0xFFFFFFFF)
			a, b, c, d = d, band(b + lrotate(sum, MD5_SHIFT[i + 1]), 0xFFFFFFFF), b, c
		end
		h1 = band(h1 + a, 0xFFFFFFFF)
		h2 = band(h2 + b, 0xFFFFFFFF)
		h3 = band(h3 + c, 0xFFFFFFFF)
		h4 = band(h4 + d, 0xFFFFFFFF)
	end
	return pack_words({ h1, h2, h3, h4 }, false)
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
