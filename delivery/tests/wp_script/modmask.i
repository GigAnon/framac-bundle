/* From Frama-C 33.0, src/plugins/wp/tests/wp_tip/modmask.i (LGPL 2.1), with
   its proof scripts in modmask.session/script/.  Run by run-tests.sh
   (wp-script) with -wp-prover qed,script: every leaf of both scripts is
   closed by Qed, so no external prover is involved.  Unfixed 33.0 says
   "Proved goals: 0 / 2" (Frama-C bug fixed upstream by ec749a964f, backported
   by lib/patch_sources.py); with the fix: 2 / 2. */

/*@
  check lemma and_modulo_us_255:
    \forall unsigned short us ; (us & 0xFF) == us % 0x100 ;
*/

/*@
  check lemma and_modulo_u:
    \forall unsigned us, integer shift;
      0 <= shift < (sizeof(us) *  8) ==> (us & ((1 << shift) - 1)) == us % (1 << shift);
*/
