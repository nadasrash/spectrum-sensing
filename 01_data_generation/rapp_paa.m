function y = rapp_paa(x, A_sat, p)
% Rapp solid-state PA model (AM/AM only):
%   y = x ./ (1 + (|x|/A_sat).^(2p)).^(1/2p)
    mag = abs(x);
    den = (1 + (mag./A_sat).^(2*p)).^(1/(2*p));
    y   = x ./ den;
end
