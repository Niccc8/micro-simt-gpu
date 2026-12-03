// mgpu_fpround.vh - Rounding functions for single precision (v5, docs/v5.md section 2).
//
// Purpose:     One copy of the IEEE 754 rounding rules for the FMA unit and the divide unit.
// Use:         `include inside a module body (no include guard, as mgpu_defs.vh).
// Assumptions: Rounding modes are the RISC-V codes: 0 RNE, 1 RTZ, 2 RDN, 3 RUP, 4 RMM.
//              Tininess is detected after rounding (RISC-V).

// fp_rinc: 1 if the magnitude rounds up. lsb, g (guard) and st (sticky) are the bits at and
// below the rounding position; s is the sign of the result.
function fp_rinc(input [2:0] rm, input s, input lsb, input g, input st);
  begin
    case (rm)
      3'd0:    fp_rinc = g && (st || lsb);
      3'd2:    fp_rinc = s && (g || st);
      3'd3:    fp_rinc = !s && (g || st);
      3'd4:    fp_rinc = g;
      default: fp_rinc = 1'b0;   // RTZ
    endcase
  end
endfunction

// fp_round: round and pack. Returns {flags[4:0], result[31:0]}; flags = {NV, DZ, OF, UF, NX}.
//   e:    biased exponent of mantissa bit 23. e < 1 means that the caller has already shifted
//         the mantissa to the subnormal position (bit 23 then has weight 2^-126 and is 0).
//   m:    the 23 mantissa bits below the hidden bit. g, st: guard and sticky bits.
//   tiny: the result is tiny after rounding (caller: e < 1, except when rounding the
//         normalized mantissa at e = 0 carries to 2^-126).
function [36:0] fp_round(input s, input signed [10:0] e, input [22:0] m, input g, input st,
                         input [2:0] rm, input tiny);
  reg        inc, ovf, nx;
  reg [7:0]  ef;
  reg [30:0] r;
  begin
    ef  = (e >= 11'sd1) ? e[7:0] : 8'd0;
    inc = fp_rinc(rm, s, m[0], g, st);
    r   = {ef, m} + {30'd0, inc};    // a mantissa carry goes into the exponent
    ovf = (e >= 11'sd255) || (r[30:23] == 8'hFF);
    nx  = g || st || ovf;
    if (ovf) begin
      // RTZ, and RDN/RUP toward zero, give the largest finite number; else infinity.
      if (rm == 3'd1 || (rm == 3'd2 && !s) || (rm == 3'd3 && s))
        fp_round = {5'b00101, s, 8'hFE, 23'h7F_FFFF};
      else
        fp_round = {5'b00101, s, 8'hFF, 23'd0};
    end else begin
      fp_round = {2'b00, 1'b0, tiny && nx, nx, s, r};
    end
  end
endfunction
