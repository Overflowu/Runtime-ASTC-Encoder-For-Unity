Shader "Hidden/AstcBenchmarkSampleMip"
{
    Properties
    {
        _MainTex ("Texture", 2D) = "white" {}
        _AstcBenchMip ("Mip", Float) = 0
    }
    SubShader
    {
        Cull Off ZWrite Off ZTest Always
        Pass
        {
            CGPROGRAM
            #pragma target 3.5
            #pragma vertex vert_img
            #pragma fragment frag
            #include "UnityCG.cginc"

            sampler2D _MainTex;
            float _AstcBenchMip;

            float4 frag(v2f_img input) : SV_Target
            {
                return tex2Dlod(_MainTex, float4(input.uv, 0, _AstcBenchMip));
            }
            ENDCG
        }
    }
}
